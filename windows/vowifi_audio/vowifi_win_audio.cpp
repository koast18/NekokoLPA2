#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <mmsystem.h>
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
