#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <mmsystem.h>
#include <objbase.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

#include "interf_dec.h"
#include "interf_enc.h"

#define NK_API extern "C" __declspec(dllexport)

namespace {

constexpr int kFrameMs = 20;
constexpr int kMaxFrameSamples = 320;  // up to 16 kHz * 20 ms
constexpr int kRingFrames = 32;         // 640 ms ring capacity
constexpr int kWaveBufCount = 8;

struct PcmRing {
  CRITICAL_SECTION lock;
  int16_t data[kRingFrames * kMaxFrameSamples];
  int head;
  int tail;
  int count;
  int frameSamples;
};

void RingInit(PcmRing* ring, int frameSamples) {
  InitializeCriticalSection(&ring->lock);
  memset(ring->data, 0, sizeof(ring->data));
  ring->head = 0;
  ring->tail = 0;
  ring->count = 0;
  ring->frameSamples = frameSamples;
}

void RingDestroy(PcmRing* ring) {
  DeleteCriticalSection(&ring->lock);
}

void RingPush(PcmRing* ring, const int16_t* samples, int count) {
  if (count <= 0 || count > kMaxFrameSamples) {
    return;
  }
  EnterCriticalSection(&ring->lock);
  if (ring->count == kRingFrames) {
    ring->head = (ring->head + 1) % kRingFrames;
    ring->count--;
  }
  int16_t* slot = ring->data + (ring->tail * kMaxFrameSamples);
  memcpy(slot, samples, static_cast<size_t>(count) * sizeof(int16_t));
  if (count < ring->frameSamples) {
    memset(
        slot + count,
        0,
        static_cast<size_t>(ring->frameSamples - count) * sizeof(int16_t));
  }
  ring->tail = (ring->tail + 1) % kRingFrames;
  ring->count++;
  LeaveCriticalSection(&ring->lock);
}

int RingPop(PcmRing* ring, int16_t* out, int maxSamples) {
  EnterCriticalSection(&ring->lock);
  if (ring->count == 0) {
    LeaveCriticalSection(&ring->lock);
    return 0;
  }
  int copySamples =
      ring->frameSamples < maxSamples ? ring->frameSamples : maxSamples;
  const int16_t* slot = ring->data + (ring->head * kMaxFrameSamples);
  memcpy(out, slot, static_cast<size_t>(copySamples) * sizeof(int16_t));
  ring->head = (ring->head + 1) % kRingFrames;
  ring->count--;
  LeaveCriticalSection(&ring->lock);
  return copySamples;
}

struct WinAudioDevice {
  int sampleRate;
  int frameSamples;
  volatile LONG running;
  volatile LONG muted;
  volatile LONG speakerBoost;

  HWAVEOUT hOut;
  HANDLE hOutEvent;
  HANDLE hOutThread;
  WAVEHDR outHdrs[kWaveBufCount];
  int16_t outBufs[kWaveBufCount][kMaxFrameSamples];
  PcmRing outRing;

  HWAVEIN hIn;
  HANDLE hInEvent;
  HANDLE hInThread;
  WAVEHDR inHdrs[kWaveBufCount];
  int16_t inBufs[kWaveBufCount][kMaxFrameSamples];
  PcmRing inRing;
};

DWORD WINAPI PlaybackThreadProc(LPVOID param) {
  auto* dev = static_cast<WinAudioDevice*>(param);
  const DWORD byteLen =
      static_cast<DWORD>(dev->frameSamples * static_cast<int>(sizeof(int16_t)));

  for (int i = 0; i < kWaveBufCount; ++i) {
    memset(&dev->outHdrs[i], 0, sizeof(WAVEHDR));
    memset(dev->outBufs[i], 0, byteLen);
    dev->outHdrs[i].lpData = reinterpret_cast<LPSTR>(dev->outBufs[i]);
    dev->outHdrs[i].dwBufferLength = byteLen;
    if (waveOutPrepareHeader(dev->hOut, &dev->outHdrs[i], sizeof(WAVEHDR)) ==
        MMSYSERR_NOERROR) {
      waveOutWrite(dev->hOut, &dev->outHdrs[i], sizeof(WAVEHDR));
    }
  }

  while (InterlockedCompareExchange(&dev->running, 1, 1) == 1) {
    WaitForSingleObject(dev->hOutEvent, 30);
    if (InterlockedCompareExchange(&dev->running, 1, 1) != 1) {
      break;
    }
    for (int i = 0; i < kWaveBufCount; ++i) {
      if ((dev->outHdrs[i].dwFlags & WHDR_DONE) == 0) {
        continue;
      }
      int got = RingPop(&dev->outRing, dev->outBufs[i], dev->frameSamples);
      if (got < dev->frameSamples) {
        memset(
            dev->outBufs[i] + got,
            0,
            static_cast<size_t>(dev->frameSamples - got) * sizeof(int16_t));
      } else if (InterlockedCompareExchange(&dev->speakerBoost, 1, 1) == 1) {
        for (int s = 0; s < dev->frameSamples; ++s) {
          int boosted = static_cast<int>(dev->outBufs[i][s]) * 2;
          if (boosted > 32767) {
            boosted = 32767;
          } else if (boosted < -32768) {
            boosted = -32768;
          }
          dev->outBufs[i][s] = static_cast<int16_t>(boosted);
        }
      }
      dev->outHdrs[i].dwBufferLength = byteLen;
      waveOutWrite(dev->hOut, &dev->outHdrs[i], sizeof(WAVEHDR));
    }
  }

  waveOutReset(dev->hOut);
  for (int i = 0; i < kWaveBufCount; ++i) {
    if ((dev->outHdrs[i].dwFlags & WHDR_PREPARED) != 0) {
      waveOutUnprepareHeader(dev->hOut, &dev->outHdrs[i], sizeof(WAVEHDR));
    }
  }
  return 0;
}

DWORD WINAPI CaptureThreadProc(LPVOID param) {
  auto* dev = static_cast<WinAudioDevice*>(param);
  const DWORD byteLen =
      static_cast<DWORD>(dev->frameSamples * static_cast<int>(sizeof(int16_t)));

  for (int i = 0; i < kWaveBufCount; ++i) {
    memset(&dev->inHdrs[i], 0, sizeof(WAVEHDR));
    memset(dev->inBufs[i], 0, byteLen);
    dev->inHdrs[i].lpData = reinterpret_cast<LPSTR>(dev->inBufs[i]);
    dev->inHdrs[i].dwBufferLength = byteLen;
    if (waveInPrepareHeader(dev->hIn, &dev->inHdrs[i], sizeof(WAVEHDR)) ==
        MMSYSERR_NOERROR) {
      waveInAddBuffer(dev->hIn, &dev->inHdrs[i], sizeof(WAVEHDR));
    }
  }
  waveInStart(dev->hIn);

  while (InterlockedCompareExchange(&dev->running, 1, 1) == 1) {
    WaitForSingleObject(dev->hInEvent, 30);
    if (InterlockedCompareExchange(&dev->running, 1, 1) != 1) {
      break;
    }
    for (int i = 0; i < kWaveBufCount; ++i) {
      if ((dev->inHdrs[i].dwFlags & WHDR_DONE) == 0) {
        continue;
      }
      const int recordedSamples =
          static_cast<int>(dev->inHdrs[i].dwBytesRecorded) /
          static_cast<int>(sizeof(int16_t));
      if (recordedSamples > 0) {
        if (InterlockedCompareExchange(&dev->muted, 1, 1) == 1) {
          memset(dev->inBufs[i], 0, byteLen);
          RingPush(&dev->inRing, dev->inBufs[i], dev->frameSamples);
        } else {
          RingPush(&dev->inRing, dev->inBufs[i], recordedSamples);
        }
      }
      dev->inHdrs[i].dwBytesRecorded = 0;
      waveInAddBuffer(dev->hIn, &dev->inHdrs[i], sizeof(WAVEHDR));
    }
  }

  waveInStop(dev->hIn);
  waveInReset(dev->hIn);
  for (int i = 0; i < kWaveBufCount; ++i) {
    if ((dev->inHdrs[i].dwFlags & WHDR_PREPARED) != 0) {
      waveInUnprepareHeader(dev->hIn, &dev->inHdrs[i], sizeof(WAVEHDR));
    }
  }
  return 0;
}

}  // namespace

NK_API void* nk_amrnb_enc_init(void) {
  return Encoder_Interface_init(0);
}

NK_API void nk_amrnb_enc_exit(void* state) {
  if (state != nullptr) {
    Encoder_Interface_exit(state);
  }
}

NK_API int nk_amrnb_enc_encode(
    void* state,
    const int16_t* pcm160,
    uint8_t* out32,
    int mode) {
  if (state == nullptr || pcm160 == nullptr || out32 == nullptr) {
    return -1;
  }
  const int safeMode = (mode >= 0 && mode <= 7) ? mode : static_cast<int>(MR122);
  return Encoder_Interface_Encode(
      state,
      static_cast<enum Mode>(safeMode),
      reinterpret_cast<const short*>(pcm160),
      reinterpret_cast<unsigned char*>(out32),
      1);
}

NK_API void* nk_amrnb_dec_init(void) {
  return Decoder_Interface_init();
}

NK_API void nk_amrnb_dec_exit(void* state) {
  if (state != nullptr) {
    Decoder_Interface_exit(state);
  }
}

NK_API void nk_amrnb_dec_decode(
    void* state,
    const uint8_t* frame,
    int16_t* pcm160,
    int bfi) {
  if (state == nullptr || frame == nullptr || pcm160 == nullptr) {
    return;
  }
  Decoder_Interface_Decode(
      state,
      reinterpret_cast<const unsigned char*>(frame),
      reinterpret_cast<short*>(pcm160),
      bfi);
}

NK_API void* nk_win_audio_open(int sampleRate) {
  if (sampleRate != 8000 && sampleRate != 16000) {
    return nullptr;
  }
  const int frameSamples = (sampleRate * kFrameMs) / 1000;
  auto* dev = static_cast<WinAudioDevice*>(calloc(1, sizeof(WinAudioDevice)));
  if (dev == nullptr) {
    return nullptr;
  }
  dev->sampleRate = sampleRate;
  dev->frameSamples = frameSamples;
  dev->running = 1;
  RingInit(&dev->outRing, frameSamples);
  RingInit(&dev->inRing, frameSamples);

  WAVEFORMATEX wfx;
  memset(&wfx, 0, sizeof(wfx));
  wfx.wFormatTag = WAVE_FORMAT_PCM;
  wfx.nChannels = 1;
  wfx.nSamplesPerSec = static_cast<DWORD>(sampleRate);
  wfx.wBitsPerSample = 16;
  wfx.nBlockAlign = 2;
  wfx.nAvgBytesPerSec = static_cast<DWORD>(sampleRate) * 2;

  dev->hOutEvent = CreateEventW(nullptr, FALSE, FALSE, nullptr);
  if (dev->hOutEvent != nullptr &&
      waveOutOpen(
          &dev->hOut,
          WAVE_MAPPER,
          &wfx,
          reinterpret_cast<DWORD_PTR>(dev->hOutEvent),
          0,
          CALLBACK_EVENT) == MMSYSERR_NOERROR) {
    dev->hOutThread = CreateThread(
        nullptr, 0, PlaybackThreadProc, dev, 0, nullptr);
  } else {
    if (dev->hOutEvent != nullptr) {
      CloseHandle(dev->hOutEvent);
      dev->hOutEvent = nullptr;
    }
    dev->hOut = nullptr;
  }

  dev->hInEvent = CreateEventW(nullptr, FALSE, FALSE, nullptr);
  if (dev->hInEvent != nullptr &&
      waveInOpen(
          &dev->hIn,
          WAVE_MAPPER,
          &wfx,
          reinterpret_cast<DWORD_PTR>(dev->hInEvent),
          0,
          CALLBACK_EVENT) == MMSYSERR_NOERROR) {
    dev->hInThread = CreateThread(
        nullptr, 0, CaptureThreadProc, dev, 0, nullptr);
  } else {
    if (dev->hInEvent != nullptr) {
      CloseHandle(dev->hInEvent);
      dev->hInEvent = nullptr;
    }
    dev->hIn = nullptr;
  }

  return dev;
}

NK_API int nk_win_audio_write_playback(
    void* handle,
    const int16_t* pcm,
    int samples) {
  if (handle == nullptr || pcm == nullptr || samples <= 0) {
    return -1;
  }
  auto* dev = static_cast<WinAudioDevice*>(handle);
  RingPush(&dev->outRing, pcm, samples);
  return 0;
}

NK_API int nk_win_audio_read_capture(
    void* handle,
    int16_t* pcmOut,
    int maxSamples) {
  if (handle == nullptr || pcmOut == nullptr || maxSamples <= 0) {
    return 0;
  }
  auto* dev = static_cast<WinAudioDevice*>(handle);
  return RingPop(&dev->inRing, pcmOut, maxSamples);
}

NK_API void nk_win_audio_set_muted(void* handle, int muted) {
  if (handle == nullptr) {
    return;
  }
  auto* dev = static_cast<WinAudioDevice*>(handle);
  InterlockedExchange(&dev->muted, muted ? 1 : 0);
}

NK_API void nk_win_audio_set_speaker(void* handle, int enabled) {
  if (handle == nullptr) {
    return;
  }
  auto* dev = static_cast<WinAudioDevice*>(handle);
  InterlockedExchange(&dev->speakerBoost, enabled ? 1 : 0);
}

NK_API void nk_win_audio_close(void* handle) {
  if (handle == nullptr) {
    return;
  }
  auto* dev = static_cast<WinAudioDevice*>(handle);
  InterlockedExchange(&dev->running, 0);
  if (dev->hOutEvent != nullptr) {
    SetEvent(dev->hOutEvent);
  }
  if (dev->hInEvent != nullptr) {
    SetEvent(dev->hInEvent);
  }
  if (dev->hOutThread != nullptr) {
    WaitForSingleObject(dev->hOutThread, 2000);
    CloseHandle(dev->hOutThread);
  }
  if (dev->hInThread != nullptr) {
    WaitForSingleObject(dev->hInThread, 2000);
    CloseHandle(dev->hInThread);
  }
  if (dev->hOut != nullptr) {
    waveOutClose(dev->hOut);
  }
  if (dev->hIn != nullptr) {
    waveInClose(dev->hIn);
  }
  if (dev->hOutEvent != nullptr) {
    CloseHandle(dev->hOutEvent);
  }
  if (dev->hInEvent != nullptr) {
    CloseHandle(dev->hInEvent);
  }
  RingDestroy(&dev->outRing);
  RingDestroy(&dev->inRing);
  free(dev);
}

namespace {

bool IsHexChar(char c) {
  return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') ||
         (c >= 'A' && c <= 'F');
}

bool IsValidGuidStr(const char* guid) {
  if (guid == nullptr || strlen(guid) != 36) {
    return false;
  }
  for (int i = 0; i < 36; ++i) {
    if (i == 8 || i == 13 || i == 18 || i == 23) {
      if (guid[i] != '-') {
        return false;
      }
    } else if (!IsHexChar(guid[i])) {
      return false;
    }
  }
  return true;
}

bool CanWriteHkcuSubkey(const char* subKey) {
  HKEY hKey = nullptr;
  DWORD disp = 0;
  const LSTATUS st = RegCreateKeyExA(
      HKEY_CURRENT_USER,
      subKey,
      0,
      nullptr,
      0,
      KEY_READ | KEY_WRITE,
      nullptr,
      &hKey,
      &disp);
  if (st != ERROR_SUCCESS || hKey == nullptr) {
    return false;
  }
  static const char kProbeVal[] = "__nlpa_probe";
  static const char kProbeData[] = "1";
  const LSTATUS wr = RegSetValueExA(
      hKey,
      kProbeVal,
      0,
      REG_SZ,
      reinterpret_cast<const BYTE*>(kProbeData),
      static_cast<DWORD>(sizeof(kProbeData)));
  if (wr == ERROR_SUCCESS) {
    RegDeleteValueA(hKey, kProbeVal);
    RegCloseKey(hKey);
    return true;
  }
  RegCloseKey(hKey);
  if (disp == REG_CREATED_NEW_KEY) {
    RegDeleteKeyA(HKEY_CURRENT_USER, subKey);
  }
  return false;
}

bool CanLoadNotifPluginDll(void) {
  constexpr size_t kBufChars = 32768;
  wchar_t* exePath = static_cast<wchar_t*>(calloc(kBufChars, sizeof(wchar_t)));
  if (exePath != nullptr) {
    const DWORD len = GetModuleFileNameW(
        nullptr, exePath, static_cast<DWORD>(kBufChars));
    if (len > 0 && len < kBufChars) {
      wchar_t* slash = wcsrchr(exePath, L'\\');
      if (slash != nullptr) {
        slash[1] = L'\0';
        const wchar_t kDllName[] = L"flutter_local_notifications_windows.dll";
        const size_t dirLen = wcslen(exePath);
        const size_t nameLen = wcslen(kDllName);
        if (dirLen + nameLen + 1 < kBufChars) {
          wcscpy_s(exePath + dirLen, kBufChars - dirLen, kDllName);
          HMODULE h = LoadLibraryExW(
              exePath, nullptr, LOAD_WITH_ALTERED_SEARCH_PATH);
          free(exePath);
          if (h != nullptr) {
            FreeLibrary(h);
            return true;
          }
          return false;
        }
      }
    }
    free(exePath);
  }
  HMODULE h = LoadLibraryW(L"flutter_local_notifications_windows.dll");
  if (h != nullptr) {
    FreeLibrary(h);
    return true;
  }
  return false;
}

bool CanCreateWinRtToastNotifier(const char* aumid) {
  HMODULE hWinRt = LoadLibraryW(L"api-ms-win-core-winrt-l1-1-0.dll");
  HMODULE hStr = LoadLibraryW(L"api-ms-win-core-winrt-string-l1-1-0.dll");
  if (hWinRt == nullptr || hStr == nullptr) {
    if (hWinRt != nullptr) FreeLibrary(hWinRt);
    if (hStr != nullptr) FreeLibrary(hStr);
    return false;
  }

  using FnWinCreateStr = HRESULT(WINAPI*)(PCWSTR, UINT32, void**);
  using FnWinDelStr = HRESULT(WINAPI*)(void*);
  using FnRoGetAct = HRESULT(WINAPI*)(void*, const IID&, void**);

  auto pCreateStr =
      reinterpret_cast<FnWinCreateStr>(GetProcAddress(hStr, "WindowsCreateString"));
  auto pDelStr =
      reinterpret_cast<FnWinDelStr>(GetProcAddress(hStr, "WindowsDeleteString"));
  auto pRoGetAct =
      reinterpret_cast<FnRoGetAct>(GetProcAddress(hWinRt, "RoGetActivationFactory"));
  if (pCreateStr == nullptr || pDelStr == nullptr || pRoGetAct == nullptr) {
    FreeLibrary(hWinRt);
    FreeLibrary(hStr);
    return false;
  }

  wchar_t wAumid[256];
  const int wLen = MultiByteToWideChar(
      CP_UTF8, 0, aumid, -1, wAumid, static_cast<int>(sizeof(wAumid) / sizeof(wchar_t)));
  if (wLen <= 1) {
    FreeLibrary(hWinRt);
    FreeLibrary(hStr);
    return false;
  }

  using FnRoInit = HRESULT(WINAPI*)(DWORD);
  using FnRoUninit = void(WINAPI*)(void);
  auto pRoInit =
      reinterpret_cast<FnRoInit>(GetProcAddress(hWinRt, "RoInitialize"));
  auto pRoUninit =
      reinterpret_cast<FnRoUninit>(GetProcAddress(hWinRt, "RoUninitialize"));

  bool needRoUninit = false;
  bool needCoUninit = false;
  if (pRoInit != nullptr && pRoUninit != nullptr) {
    const HRESULT roHr = pRoInit(0);  // RO_INIT_SINGLETHREADED
    needRoUninit = (roHr == S_OK || roHr == S_FALSE);
    if (FAILED(roHr) && roHr != RPC_E_CHANGED_MODE) {
      FreeLibrary(hWinRt);
      FreeLibrary(hStr);
      return false;
    }
  } else {
    const HRESULT coHr = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    needCoUninit = (coHr == S_OK || coHr == S_FALSE);
    if (FAILED(coHr) && coHr != RPC_E_CHANGED_MODE) {
      FreeLibrary(hWinRt);
      FreeLibrary(hStr);
      return false;
    }
  }

  static const wchar_t kClassName[] =
      L"Windows.UI.Notifications.ToastNotificationManager";
  // IID_IToastNotificationManagerStatics = {50AC103F-D235-4598-BBEF-98FE4D1A3AD4}
  static const IID kIidToastMgr = {
      0x50AC103F, 0xD235, 0x4598, {0xBB, 0xEF, 0x98, 0xFE, 0x4D, 0x1A, 0x3A, 0xD4}};

  void* hCls = nullptr;
  void* hId = nullptr;
  void* factory = nullptr;
  void* notifier = nullptr;
  bool ok = false;

  if (SUCCEEDED(pCreateStr(kClassName, static_cast<UINT32>(wcslen(kClassName)), &hCls)) &&
      SUCCEEDED(pCreateStr(wAumid, static_cast<UINT32>(wcslen(wAumid)), &hId))) {
    if (SUCCEEDED(pRoGetAct(hCls, kIidToastMgr, &factory)) && factory != nullptr) {
      using FnRelease = ULONG(__stdcall*)(void*);
      using FnCreateWithId = HRESULT(__stdcall*)(void*, void*, void**);
      void** vtbl = *reinterpret_cast<void***>(factory);
      auto createWithId = reinterpret_cast<FnCreateWithId>(vtbl[7]);
      if (SUCCEEDED(createWithId(factory, hId, &notifier)) && notifier != nullptr) {
        ok = true;
        void** nvtbl = *reinterpret_cast<void***>(notifier);
        reinterpret_cast<FnRelease>(nvtbl[2])(notifier);
      }
      reinterpret_cast<FnRelease>(vtbl[2])(factory);
    }
  }

  if (hId != nullptr) pDelStr(hId);
  if (hCls != nullptr) pDelStr(hCls);
  if (needRoUninit && pRoUninit != nullptr) pRoUninit();
  if (needCoUninit) CoUninitialize();
  FreeLibrary(hWinRt);
  FreeLibrary(hStr);
  return ok;
}

}  // namespace

NK_API int nk_win_is_low_integrity(void) {
  HANDLE hToken = nullptr;
  if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &hToken)) {
    return 0;
  }
  BYTE stackBuf[256];
  DWORD retLen = 0;
  int result = 0;
  if (GetTokenInformation(hToken, TokenIntegrityLevel, stackBuf, sizeof(stackBuf), &retLen) &&
      retLen >= sizeof(TOKEN_MANDATORY_LABEL)) {
    auto* til = reinterpret_cast<TOKEN_MANDATORY_LABEL*>(stackBuf);
    if (til->Label.Sid != nullptr && IsValidSid(til->Label.Sid)) {
      const UCHAR count = *GetSidSubAuthorityCount(til->Label.Sid);
      if (count > 0) {
        const DWORD rid = *GetSidSubAuthority(til->Label.Sid, static_cast<DWORD>(count - 1));
        if (rid < SECURITY_MANDATORY_MEDIUM_RID) {
          result = 1;
        }
      }
    }
  }
  CloseHandle(hToken);
  return result;
}

NK_API int nk_win_toast_preflight(const char* aumid, const char* guid) {
  if (aumid == nullptr || *aumid == '\0' || strlen(aumid) > 160 ||
      !IsValidGuidStr(guid)) {
    return 0;
  }
  if (nk_win_is_low_integrity() != 0) {
    return 0;
  }
  char backupKey[280];
  char appInfoKey[280];
  _snprintf_s(
      backupKey,
      sizeof(backupKey),
      _TRUNCATE,
      "Software\\Microsoft\\Windows\\CurrentVersion\\PushNotifications\\Backup\\%s",
      aumid);
  _snprintf_s(
      appInfoKey,
      sizeof(appInfoKey),
      _TRUNCATE,
      "Software\\Classes\\AppUserModelId\\%s",
      aumid);
  if (!CanWriteHkcuSubkey(backupKey) || !CanWriteHkcuSubkey(appInfoKey)) {
    return 0;
  }
  if (!CanLoadNotifPluginDll()) {
    return 0;
  }
  if (!CanCreateWinRtToastNotifier(aumid)) {
    return 0;
  }
  return 1;
}
