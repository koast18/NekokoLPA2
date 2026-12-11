import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'epdg_tunnel.dart';

enum VoiceCodecType {
  pcma('PCMA', 8, 8000),
  pcmu('PCMU', 0, 8000),
  amr('AMR', 97, 8000);

  const VoiceCodecType(this.displayName, this.defaultPayloadType, this.clockRate);

  final String displayName;
  final int defaultPayloadType;
  final int clockRate;
}

class NegotiatedVoiceCodec {
  const NegotiatedVoiceCodec({
    required this.type,
    required this.payloadType,
    this.amrOctetAligned = true,
    this.amrMode = 7,
  });

  final VoiceCodecType type;
  final int payloadType;
  final bool amrOctetAligned;
  final int amrMode;
}

class ParsedRemoteSdp {
  const ParsedRemoteSdp({
    required this.remoteIp,
    required this.remotePort,
    required this.chosenCodec,
    required this.dtmfPayloadType,
  });

  final String remoteIp;
  final int remotePort;
  final NegotiatedVoiceCodec? chosenCodec;
  final int dtmfPayloadType;
}

class SdpCodec {
  static String buildOffer(
    String localIp,
    int localRtpPort, {
    bool amrSupported = true,
  }) {
    final ip = _stripIpBrackets(localIp);
    final family = ip.contains(':') ? 'IP6' : 'IP4';
    final sid = DateTime.now().millisecondsSinceEpoch;
    if (!amrSupported) {
      return 'v=0\r\n'
          'o=- $sid 1 IN $family $ip\r\n'
          's=NekokoLPA2\r\n'
          'c=IN $family $ip\r\n'
          't=0 0\r\n'
          'm=audio $localRtpPort RTP/AVP 8 0 101\r\n'
          'a=rtpmap:8 PCMA/8000\r\n'
          'a=rtpmap:0 PCMU/8000\r\n'
          'a=rtpmap:101 telephone-event/8000\r\n'
          'a=fmtp:101 0-15\r\n'
          'a=ptime:20\r\n'
          'a=maxptime:40\r\n'
          'a=sendrecv\r\n';
    }
    return 'v=0\r\n'
        'o=- $sid 1 IN $family $ip\r\n'
        's=NekokoLPA2\r\n'
        'c=IN $family $ip\r\n'
        't=0 0\r\n'
        'm=audio $localRtpPort RTP/AVP 8 0 97 98 101\r\n'
        'a=rtpmap:8 PCMA/8000\r\n'
        'a=rtpmap:0 PCMU/8000\r\n'
        'a=rtpmap:97 AMR/8000\r\n'
        'a=fmtp:97 octet-align=1;mode-set=7;max-red=0\r\n'
        'a=rtpmap:98 AMR/8000\r\n'
        'a=fmtp:98 octet-align=0;mode-set=7;max-red=0\r\n'
        'a=rtpmap:101 telephone-event/8000\r\n'
        'a=fmtp:101 0-15\r\n'
        'a=ptime:20\r\n'
        'a=maxptime:40\r\n'
        'a=sendrecv\r\n';
  }

  static String buildAnswer(
    String localIp,
    int localRtpPort,
    ParsedRemoteSdp offer,
  ) {
    final ip = _stripIpBrackets(localIp);
    final family = ip.contains(':') ? 'IP6' : 'IP4';
    final sid = DateTime.now().millisecondsSinceEpoch;
    final codec = offer.chosenCodec;
    if (codec == null) {
      return buildOffer(ip, localRtpPort);
    }
    final pt = codec.payloadType;
    final payloads = <String>['$pt'];
    final attrs = StringBuffer();
    switch (codec.type) {
      case VoiceCodecType.pcma:
        attrs.write('a=rtpmap:$pt PCMA/8000\r\n');
        break;
      case VoiceCodecType.pcmu:
        attrs.write('a=rtpmap:$pt PCMU/8000\r\n');
        break;
      case VoiceCodecType.amr:
        attrs.write('a=rtpmap:$pt AMR/8000\r\n');
        final align = codec.amrOctetAligned ? 'octet-align=1;' : '';
        attrs.write(
          'a=fmtp:$pt ${align}mode-set=${codec.amrMode};max-red=0\r\n',
        );
        break;
    }
    if (offer.dtmfPayloadType >= 0) {
      payloads.add('${offer.dtmfPayloadType}');
      attrs.write('a=rtpmap:${offer.dtmfPayloadType} telephone-event/8000\r\n');
      attrs.write('a=fmtp:${offer.dtmfPayloadType} 0-15\r\n');
    }
    return 'v=0\r\n'
        'o=- $sid 1 IN $family $ip\r\n'
        's=NekokoLPA2\r\n'
        'c=IN $family $ip\r\n'
        't=0 0\r\n'
        'm=audio $localRtpPort RTP/AVP ${payloads.join(' ')}\r\n'
        '${attrs.toString()}'
        'a=ptime:20\r\n'
        'a=maxptime:20\r\n'
        'a=sendrecv\r\n';
  }

  static ParsedRemoteSdp? parseRemoteSdp(
    String sdp, {
    bool amrSupported = true,
  }) {
    var sessionIp = '';
    var audioIp = '';
    var audioPort = 0;
    var inAudio = false;
    var audioPayloads = const <String>[];
    final rtpmap = <String, String>{};
    final fmtp = <String, String>{};

    for (final rawLine in sdp.split(RegExp(r'\r?\n'))) {
      final line = rawLine.trim();
      if (line.isEmpty) {
        continue;
      }
      if (line.startsWith('c=IN ')) {
        final parts = line.split(RegExp(r'\s+'));
        if (parts.length >= 3) {
          final ip = parts[2].split('/').first;
          if (inAudio) {
            audioIp = ip;
          } else {
            sessionIp = ip;
          }
        }
        continue;
      }
      if (line.startsWith('m=')) {
        if (line.startsWith('m=audio ')) {
          inAudio = true;
          final parts = line.split(RegExp(r'\s+'));
          if (parts.length >= 4) {
            audioPort = int.tryParse(parts[1]) ?? 0;
            audioPayloads = parts.sublist(3);
          }
        } else {
          inAudio = false;
        }
        continue;
      }
      if (!inAudio) {
        continue;
      }
      if (line.toLowerCase().startsWith('a=rtpmap:')) {
        final rest = line.substring('a=rtpmap:'.length).trim();
        final sp = rest.indexOf(RegExp(r'\s+'));
        if (sp > 0) {
          rtpmap[rest.substring(0, sp)] = rest
              .substring(sp + 1)
              .trim()
              .toUpperCase();
        }
      } else if (line.toLowerCase().startsWith('a=fmtp:')) {
        final rest = line.substring('a=fmtp:'.length).trim();
        final sp = rest.indexOf(RegExp(r'\s+'));
        if (sp > 0) {
          fmtp[rest.substring(0, sp)] = rest.substring(sp + 1).trim();
        }
      }
    }

    final remoteIp = audioIp.isNotEmpty ? audioIp : sessionIp;
    if (remoteIp.isEmpty || audioPort <= 0 || audioPort > 65535) {
      return null;
    }

    var dtmfPt = -1;
    for (final pt in audioPayloads) {
      final mapping = rtpmap[pt] ?? '';
      if (mapping.startsWith('TELEPHONE-EVENT/8000')) {
        dtmfPt = int.tryParse(pt) ?? -1;
        break;
      }
    }

    // Pick the first payload advertised in remote m=audio order that we support.
    NegotiatedVoiceCodec? chosen;
    for (final ptStr in audioPayloads) {
      final pt = int.tryParse(ptStr);
      if (pt == null || pt < 0 || pt > 127) {
        continue;
      }
      final mapping = rtpmap[ptStr] ?? '';
      if (mapping == 'PCMA/8000' ||
          mapping == 'PCMA/8000/1' ||
          (pt == 8 && mapping.isEmpty)) {
        chosen = NegotiatedVoiceCodec(type: VoiceCodecType.pcma, payloadType: pt);
        break;
      }
      if (mapping == 'PCMU/8000' ||
          mapping == 'PCMU/8000/1' ||
          (pt == 0 && mapping.isEmpty)) {
        chosen = NegotiatedVoiceCodec(type: VoiceCodecType.pcmu, payloadType: pt);
        break;
      }
      if (amrSupported &&
          (mapping == 'AMR/8000' || mapping == 'AMR/8000/1')) {
        final params = fmtp[ptStr] ?? '';
        final octetAligned = _hasParam(params, 'octet-align', '1');
        final mode = _bestAmrMode(params);
        chosen = NegotiatedVoiceCodec(
          type: VoiceCodecType.amr,
          payloadType: pt,
          amrOctetAligned: octetAligned,
          amrMode: mode,
        );
        break;
      }
    }

    return ParsedRemoteSdp(
      remoteIp: remoteIp,
      remotePort: audioPort,
      chosenCodec: chosen,
      dtmfPayloadType: dtmfPt,
    );
  }

  static bool _hasParam(String fmtp, String name, String expected) {
    for (final field in fmtp.split(';')) {
      final eq = field.indexOf('=');
      if (eq <= 0) {
        continue;
      }
      if (field.substring(0, eq).trim().toLowerCase() == name.toLowerCase() &&
          field.substring(eq + 1).trim() == expected) {
        return true;
      }
    }
    return false;
  }

  static int _bestAmrMode(String fmtp) {
    for (final field in fmtp.split(';')) {
      final eq = field.indexOf('=');
      if (eq <= 0) {
        continue;
      }
      if (field.substring(0, eq).trim().toLowerCase() == 'mode-set') {
        var best = -1;
        for (final piece in field.substring(eq + 1).split(',')) {
          final m = int.tryParse(piece.trim());
          if (m != null && m >= 0 && m <= 7 && m > best) {
            best = m;
          }
        }
        if (best >= 0) {
          return best;
        }
      }
    }
    return 7;
  }

  static String _stripIpBrackets(String ip) {
    final trimmed = ip.trim();
    if (trimmed.startsWith('[') && trimmed.endsWith(']')) {
      return trimmed.substring(1, trimmed.length - 1);
    }
    return trimmed;
  }
}

class G711Codec {
  static Uint8List encodePcma(Int16List pcm) {
    final out = Uint8List(pcm.length);
    for (var i = 0; i < pcm.length; i++) {
      out[i] = _linearToALaw(pcm[i]);
    }
    return out;
  }

  static Int16List decodePcma(Uint8List encoded) {
    final out = Int16List(encoded.length);
    for (var i = 0; i < encoded.length; i++) {
      out[i] = _aLawToLinear(encoded[i]);
    }
    return out;
  }

  static Uint8List encodePcmu(Int16List pcm) {
    final out = Uint8List(pcm.length);
    for (var i = 0; i < pcm.length; i++) {
      out[i] = _linearToMuLaw(pcm[i]);
    }
    return out;
  }

  static Int16List decodePcmu(Uint8List encoded) {
    final out = Int16List(encoded.length);
    for (var i = 0; i < encoded.length; i++) {
      out[i] = _muLawToLinear(encoded[i]);
    }
    return out;
  }

  static int _linearToMuLaw(int sample) {
    var s = sample;
    var sign = 0;
    if (s < 0) {
      sign = 0x80;
      s = -s;
    }
    if (s > 32635) {
      s = 32635;
    }
    s += 132;
    var exp = 7;
    for (var mask = 0x4000; exp > 0 && (s & mask) == 0; mask >>= 1) {
      exp--;
    }
    final mant = (s >> (exp + 3)) & 0x0F;
    return (~(sign | (exp << 4) | mant)) & 0xFF;
  }

  static int _muLawToLinear(int v) {
    final inv = (~v) & 0xFF;
    var t = ((inv & 0x0F) << 3) + 132;
    t <<= (inv & 0x70) >> 4;
    return (inv & 0x80) != 0 ? (132 - t) : (t - 132);
  }

  static int _linearToALaw(int sample) {
    var s = sample;
    var sign = 0x80;
    if (s < 0) {
      sign = 0;
      s = -s - 1;
    }
    if (s > 32767) {
      s = 32767;
    }
    var exp = 0;
    if (s >= 256) {
      for (var v = s >> 8; v > 1; v >>= 1) {
        exp++;
      }
      exp++;
      if (exp > 7) {
        exp = 7;
      }
    }
    final mant = exp == 0 ? ((s >> 4) & 0x0F) : ((s >> (exp + 3)) & 0x0F);
    return ((sign | (exp << 4) | mant) ^ 0x55) & 0xFF;
  }

  static int _aLawToLinear(int v) {
    final unmasked = v ^ 0x55;
    var t = (unmasked & 0x0F) << 4;
    final exp = (unmasked & 0x70) >> 4;
    if (exp == 0) {
      t += 8;
    } else {
      t += 0x108;
      t <<= (exp - 1);
    }
    return (unmasked & 0x80) == 0 ? -t : t;
  }
}

typedef _NkAmrEncInitNative = Pointer<Void> Function();
typedef _NkAmrEncInitDart = Pointer<Void> Function();
typedef _NkAmrEncExitNative = Void Function(Pointer<Void>);
typedef _NkAmrEncExitDart = void Function(Pointer<Void>);
typedef _NkAmrEncEncodeNative =
    Int32 Function(Pointer<Void>, Pointer<Int16>, Pointer<Uint8>, Int32);
typedef _NkAmrEncEncodeDart =
    int Function(Pointer<Void>, Pointer<Int16>, Pointer<Uint8>, int);
typedef _NkAmrDecInitNative = Pointer<Void> Function();
typedef _NkAmrDecInitDart = Pointer<Void> Function();
typedef _NkAmrDecExitNative = Void Function(Pointer<Void>);
typedef _NkAmrDecExitDart = void Function(Pointer<Void>);
typedef _NkAmrDecDecodeNative =
    Void Function(Pointer<Void>, Pointer<Uint8>, Pointer<Int16>, Int32);
typedef _NkAmrDecDecodeDart =
    void Function(Pointer<Void>, Pointer<Uint8>, Pointer<Int16>, int);

typedef _NkAudioOpenNative = Pointer<Void> Function(Int32);
typedef _NkAudioOpenDart = Pointer<Void> Function(int);
typedef _NkAudioWriteNative = Int32 Function(Pointer<Void>, Pointer<Int16>, Int32);
typedef _NkAudioWriteDart = int Function(Pointer<Void>, Pointer<Int16>, int);
typedef _NkAudioReadNative = Int32 Function(Pointer<Void>, Pointer<Int16>, Int32);
typedef _NkAudioReadDart = int Function(Pointer<Void>, Pointer<Int16>, int);
typedef _NkAudioSetFlagNative = Void Function(Pointer<Void>, Int32);
typedef _NkAudioSetFlagDart = void Function(Pointer<Void>, int);
typedef _NkAudioCloseNative = Void Function(Pointer<Void>);
typedef _NkAudioCloseDart = void Function(Pointer<Void>);
typedef _NkWinFlagNative = Int32 Function();
typedef _NkWinFlagDart = int Function();
typedef _NkToastPreflightNative = Int32 Function(Pointer<Utf8>, Pointer<Utf8>);
typedef _NkToastPreflightDart = int Function(Pointer<Utf8>, Pointer<Utf8>);

class WinAudioNative {
  WinAudioNative._(DynamicLibrary lib)
    : _amrEncInit = lib.lookupFunction<_NkAmrEncInitNative, _NkAmrEncInitDart>(
        'nk_amrnb_enc_init',
      ),
      _amrEncExit = lib.lookupFunction<_NkAmrEncExitNative, _NkAmrEncExitDart>(
        'nk_amrnb_enc_exit',
      ),
      _amrEncEncode = lib
          .lookupFunction<_NkAmrEncEncodeNative, _NkAmrEncEncodeDart>(
            'nk_amrnb_enc_encode',
          ),
      _amrDecInit = lib.lookupFunction<_NkAmrDecInitNative, _NkAmrDecInitDart>(
        'nk_amrnb_dec_init',
      ),
      _amrDecExit = lib.lookupFunction<_NkAmrDecExitNative, _NkAmrDecExitDart>(
        'nk_amrnb_dec_exit',
      ),
      _amrDecDecode = lib
          .lookupFunction<_NkAmrDecDecodeNative, _NkAmrDecDecodeDart>(
            'nk_amrnb_dec_decode',
          ),
      _audioOpen = lib.lookupFunction<_NkAudioOpenNative, _NkAudioOpenDart>(
        'nk_win_audio_open',
      ),
      _audioWrite = lib.lookupFunction<_NkAudioWriteNative, _NkAudioWriteDart>(
        'nk_win_audio_write_playback',
      ),
      _audioRead = lib.lookupFunction<_NkAudioReadNative, _NkAudioReadDart>(
        'nk_win_audio_read_capture',
      ),
      _audioSetMuted = lib
          .lookupFunction<_NkAudioSetFlagNative, _NkAudioSetFlagDart>(
            'nk_win_audio_set_muted',
          ),
      _audioSetSpeaker = lib
          .lookupFunction<_NkAudioSetFlagNative, _NkAudioSetFlagDart>(
            'nk_win_audio_set_speaker',
          ),
      _audioClose = lib.lookupFunction<_NkAudioCloseNative, _NkAudioCloseDart>(
        'nk_win_audio_close',
      ),
      _isLowIntegrity = _tryLookupFlag(lib, 'nk_win_is_low_integrity'),
      _toastPreflight = _tryLookupToastPreflight(lib);

  static _NkWinFlagDart? _tryLookupFlag(DynamicLibrary lib, String name) {
    try {
      return lib.lookupFunction<_NkWinFlagNative, _NkWinFlagDart>(name);
    } catch (_) {
      return null;
    }
  }

  static _NkToastPreflightDart? _tryLookupToastPreflight(DynamicLibrary lib) {
    try {
      return lib.lookupFunction<_NkToastPreflightNative, _NkToastPreflightDart>(
        'nk_win_toast_preflight',
      );
    } catch (_) {
      return null;
    }
  }

  static WinAudioNative? _cached;
  static bool _attempted = false;

  static WinAudioNative? tryLoad() {
    if (_attempted) {
      return _cached;
    }
    _attempted = true;
    if (!Platform.isWindows) {
      return null;
    }
    try {
      final exeDir = File(Platform.resolvedExecutable).parent.path;
      final candidate = '$exeDir${Platform.pathSeparator}vowifi_win_audio.dll';
      final lib = File(candidate).existsSync()
          ? DynamicLibrary.open(candidate)
          : DynamicLibrary.open('vowifi_win_audio.dll');
      _cached = WinAudioNative._(lib);
    } catch (_) {
      _cached = null;
    }
    return _cached;
  }

  static bool isWindowsLowIntegrity() {
    if (!Platform.isWindows) {
      return false;
    }
    final fn = tryLoad()?._isLowIntegrity;
    if (fn == null) {
      return false;
    }
    return fn() != 0;
  }

  static bool canInitWindowsToast(String aumid, String guid) {
    if (!Platform.isWindows) {
      return true;
    }
    final native = tryLoad();
    final fn = native?._toastPreflight;
    if (fn == null) {
      return false;
    }
    final pAumid = aumid.toNativeUtf8();
    final pGuid = guid.toNativeUtf8();
    try {
      return fn(pAumid, pGuid) != 0;
    } finally {
      calloc.free(pAumid);
      calloc.free(pGuid);
    }
  }

  final _NkAmrEncInitDart _amrEncInit;
  final _NkAmrEncExitDart _amrEncExit;
  final _NkAmrEncEncodeDart _amrEncEncode;
  final _NkAmrDecInitDart _amrDecInit;
  final _NkAmrDecExitDart _amrDecExit;
  final _NkAmrDecDecodeDart _amrDecDecode;

  final _NkAudioOpenDart _audioOpen;
  final _NkAudioWriteDart _audioWrite;
  final _NkAudioReadDart _audioRead;
  final _NkAudioSetFlagDart _audioSetMuted;
  final _NkAudioSetFlagDart _audioSetSpeaker;
  final _NkAudioCloseDart _audioClose;
  final _NkWinFlagDart? _isLowIntegrity;
  final _NkToastPreflightDart? _toastPreflight;
}

class AmrNbNativeCodec {
  AmrNbNativeCodec._(this._native)
    : _enc = _native._amrEncInit(),
      _dec = _native._amrDecInit(),
      _pcmScratch = calloc<Int16>(160),
      _frameScratch = calloc<Uint8>(64);

  final WinAudioNative _native;
  final Pointer<Void> _enc;
  final Pointer<Void> _dec;
  final Pointer<Int16> _pcmScratch;
  final Pointer<Uint8> _frameScratch;
  bool _closed = false;

  // Speech bits per AMR-NB frame type 0..8 (TS 26.101 / RFC 4867).
  static const List<int> _speechBitsByFt = <int>[
    95,
    103,
    118,
    134,
    148,
    159,
    204,
    244,
    39,
  ];

  static AmrNbNativeCodec? create() {
    final native = WinAudioNative.tryLoad();
    if (native == null) {
      return null;
    }
    return AmrNbNativeCodec._(native);
  }

  Uint8List encodeRtpPayload(
    Int16List pcm160, {
    int mode = 7,
    bool octetAligned = true,
  }) {
    if (_closed || _enc == nullptr || pcm160.length != 160) {
      return Uint8List(0);
    }
    final view = _pcmScratch.asTypedList(160);
    view.setAll(0, pcm160);
    final len = _native._amrEncEncode(_enc, _pcmScratch, _frameScratch, mode);
    if (len <= 1 || len > 63) {
      return Uint8List(0);
    }
    final storage = _frameScratch.asTypedList(len);
    final octetPayload = Uint8List(1 + len);
    octetPayload[0] = 0xF0; // CMR=15 (no mode request)
    octetPayload.setRange(1, 1 + len, storage);
    if (octetAligned) {
      return octetPayload;
    }
    return _octetAlignedToBandwidthEfficient(octetPayload);
  }

  List<Int16List> decodeRtpPayload(
    Uint8List payload, {
    required bool octetAligned,
  }) {
    if (_closed || _dec == nullptr || payload.isEmpty) {
      return const <Int16List>[];
    }
    final frames = octetAligned
        ? _splitOctetAlignedFrames(payload)
        : _splitBandwidthEfficientFrames(payload);
    if (frames.isEmpty) {
      return const <Int16List>[];
    }
    final decoded = <Int16List>[];
    for (final frame in frames) {
      final ft = (frame[0] >> 3) & 0x0F;
      final q = (frame[0] & 0x04) != 0;
      if (ft == 15) {
        decoded.add(Int16List(160));
        continue;
      }
      if (ft > 8 || !q) {
        decoded.add(Int16List(160));
        continue;
      }
      _frameScratch.asTypedList(frame.length).setAll(0, frame);
      _native._amrDecDecode(_dec, _frameScratch, _pcmScratch, 0);
      decoded.add(Int16List.fromList(_pcmScratch.asTypedList(160)));
    }
    return decoded;
  }

  static List<Uint8List> _splitOctetAlignedFrames(Uint8List payload) {
    if (payload.length < 2) {
      return const <Uint8List>[];
    }
    final tocs = <int>[];
    var offset = 1; // skip CMR byte
    while (offset < payload.length) {
      final toc = payload[offset++];
      tocs.add(toc);
      if ((toc & 0x80) == 0) {
        break;
      }
    }
    final out = <Uint8List>[];
    for (final toc in tocs) {
      final ft = (toc >> 3) & 0x0F;
      if (ft == 15) {
        out.add(Uint8List.fromList(<int>[toc]));
        continue;
      }
      if (ft > 8) {
        break;
      }
      final speechBytes = (_speechBitsByFt[ft] + 7) >> 3;
      if (offset + speechBytes > payload.length) {
        break;
      }
      final frame = Uint8List(1 + speechBytes);
      frame[0] = toc & 0x7F;
      frame.setRange(1, 1 + speechBytes, payload, offset);
      offset += speechBytes;
      out.add(frame);
    }
    return out;
  }

  static List<Uint8List> _splitBandwidthEfficientFrames(Uint8List payload) {
    final totalBits = payload.length * 8;
    if (totalBits < 10) {
      return const <Uint8List>[];
    }
    var bitPos = 4; // skip 4-bit CMR
    final tocs = <({int ft, int q})>[];
    while (bitPos + 6 <= totalBits) {
      final f = _readBit(payload, bitPos++);
      final ft = _readBits(payload, bitPos, 4);
      bitPos += 4;
      final q = _readBit(payload, bitPos++);
      tocs.add((ft: ft, q: q));
      if (f == 0) {
        break;
      }
    }
    final out = <Uint8List>[];
    for (final toc in tocs) {
      if (toc.ft == 15) {
        out.add(Uint8List.fromList(<int>[(15 << 3) | (toc.q << 2)]));
        continue;
      }
      if (toc.ft > 8) {
        break;
      }
      final bits = _speechBitsByFt[toc.ft];
      if (bitPos + bits > totalBits) {
        break;
      }
      final speechBytes = (bits + 7) >> 3;
      final frame = Uint8List(1 + speechBytes);
      frame[0] = ((toc.ft & 0x0F) << 3) | ((toc.q & 0x01) << 2);
      for (var i = 0; i < bits; i++) {
        if (_readBit(payload, bitPos + i) != 0) {
          frame[1 + (i >> 3)] |= 1 << (7 - (i & 7));
        }
      }
      bitPos += bits;
      out.add(frame);
    }
    return out;
  }

  static Uint8List _octetAlignedToBandwidthEfficient(Uint8List payload) {
    if (payload.length < 2) {
      return Uint8List(0);
    }
    final toc = payload[1];
    final ft = (toc >> 3) & 0x0F;
    if (ft > 8) {
      return Uint8List(0);
    }
    final bits = _speechBitsByFt[ft];
    final outLen = (4 + 6 + bits + 7) >> 3;
    final out = Uint8List(outLen);
    _writeBits(out, 0, payload[0] >> 4, 4);
    _writeBits(out, 4, 0, 1);
    _writeBits(out, 5, ft, 4);
    _writeBits(out, 9, (toc >> 2) & 0x01, 1);
    for (var i = 0; i < bits; i++) {
      final srcBit = _readBit(payload, 16 + i);
      _writeBit(out, 10 + i, srcBit);
    }
    return out;
  }

  static int _readBit(Uint8List data, int bit) =>
      (data[bit >> 3] >> (7 - (bit & 7))) & 1;

  static int _readBits(Uint8List data, int offset, int count) {
    var val = 0;
    for (var i = 0; i < count; i++) {
      val = (val << 1) | _readBit(data, offset + i);
    }
    return val;
  }

  static void _writeBit(Uint8List data, int bit, int value) {
    if (value != 0) {
      data[bit >> 3] |= 1 << (7 - (bit & 7));
    }
  }

  static void _writeBits(Uint8List data, int offset, int value, int count) {
    for (var i = 0; i < count; i++) {
      _writeBit(data, offset + i, (value >> (count - 1 - i)) & 1);
    }
  }

  void dispose() {
    if (_closed) {
      return;
    }
    _closed = true;
    if (_enc != nullptr) {
      _native._amrEncExit(_enc);
    }
    if (_dec != nullptr) {
      _native._amrDecExit(_dec);
    }
    calloc.free(_pcmScratch);
    calloc.free(_frameScratch);
  }
}

class WinAudioDeviceHandle {
  WinAudioDeviceHandle._(this._native, this._handle)
    : _pcmOut = calloc<Int16>(320),
      _pcmIn = calloc<Int16>(320);

  final WinAudioNative _native;
  final Pointer<Void> _handle;
  final Pointer<Int16> _pcmOut;
  final Pointer<Int16> _pcmIn;
  bool _closed = false;

  static WinAudioDeviceHandle? open({int sampleRate = 8000}) {
    final native = WinAudioNative.tryLoad();
    if (native == null) {
      return null;
    }
    final handle = native._audioOpen(sampleRate);
    if (handle == nullptr) {
      return null;
    }
    return WinAudioDeviceHandle._(native, handle);
  }

  void writePlayback(Int16List pcm) {
    if (_closed || pcm.isEmpty) {
      return;
    }
    final count = min(pcm.length, 320);
    _pcmOut.asTypedList(count).setAll(0, Int16List.sublistView(pcm, 0, count));
    _native._audioWrite(_handle, _pcmOut, count);
  }

  Int16List? readCapture(int expectedSamples) {
    if (_closed) {
      return null;
    }
    final n = _native._audioRead(_handle, _pcmIn, min(expectedSamples, 320));
    if (n <= 0) {
      return null;
    }
    return Int16List.fromList(_pcmIn.asTypedList(n));
  }

  void setMuted(bool muted) {
    if (!_closed) {
      _native._audioSetMuted(_handle, muted ? 1 : 0);
    }
  }

  void setSpeaker(bool enabled) {
    if (!_closed) {
      _native._audioSetSpeaker(_handle, enabled ? 1 : 0);
    }
  }

  void close() {
    if (_closed) {
      return;
    }
    _closed = true;
    _native._audioClose(_handle);
    calloc.free(_pcmOut);
    calloc.free(_pcmIn);
  }
}

class VowifiCallMediaEngine {
  VowifiCallMediaEngine({
    required this.tunnel,
    required this.localRtpPort,
    this.onLog,
    this.onStatsUpdated,
    this.onFirstRtpReceived,
  }) : _ssrc = Random.secure().nextInt(0x7FFFFFFF),
       _rtpSeq = Random.secure().nextInt(0x10000),
       _rtpTimestamp = Random.secure().nextInt(0x7FFFFFFF) {
    tunnel.registerUdpListener(localRtpPort, _onUdpPacket);
  }

  final VowifiEpdgTunnel tunnel;
  final int localRtpPort;
  final void Function(String line)? onLog;
  final void Function()? onStatsUpdated;
  final void Function()? onFirstRtpReceived;

  final int _ssrc;
  int _rtpSeq;
  int _rtpTimestamp;

  InternetAddress? _remoteIp;
  int _remotePort = 0;
  NegotiatedVoiceCodec? _codec;
  int _dtmfPayloadType = 101;
  bool _muted = false;
  bool _speaker = false;
  bool _sendingDtmf = false;
  bool _closed = false;
  bool _firstRxNotified = false;

  int rtpTxCount = 0;
  int rtpRxCount = 0;
  int audioRxFrames = 0;
  int audioMaxPeak = 0;

  AmrNbNativeCodec? _amrCodec;
  WinAudioDeviceHandle? _audioDev;
  Timer? _uplinkTimer;

  static bool get isAmrAvailable => WinAudioNative.tryLoad() != null;

  bool get isMuted => _muted;
  bool get isSpeakerOn => _speaker;

  void setMuted(bool muted) {
    _muted = muted;
    _audioDev?.setMuted(muted);
    onStatsUpdated?.call();
  }

  void setSpeaker(bool enabled) {
    _speaker = enabled;
    _audioDev?.setSpeaker(enabled);
    onStatsUpdated?.call();
  }

  Future<void> startOrUpdate({
    required InternetAddress remoteIp,
    required int remotePort,
    required NegotiatedVoiceCodec codec,
    int dtmfPayloadType = 101,
  }) async {
    if (_closed) {
      return;
    }
    _remoteIp = remoteIp;
    _remotePort = remotePort;
    _codec = codec;
    if (dtmfPayloadType >= 0) {
      _dtmfPayloadType = dtmfPayloadType;
    }
    if (codec.type == VoiceCodecType.amr) {
      _amrCodec ??= AmrNbNativeCodec.create();
    }
    _audioDev ??= WinAudioDeviceHandle.open(sampleRate: codec.type.clockRate);
    _audioDev?.setMuted(_muted);
    _audioDev?.setSpeaker(_speaker);
    onLog?.call(
      'RTP media configured remote=${remoteIp.address}:$remotePort local=$localRtpPort codec=${codec.type.displayName} pt=${codec.payloadType} amrAlign=${codec.amrOctetAligned} mode=${codec.amrMode} audioDev=${_audioDev != null}',
    );
    _uplinkTimer ??= Timer.periodic(
      const Duration(milliseconds: 20),
      (_) => _sendUplinkFrame(),
    );
  }

  Future<void> sendDtmf(String digit) async {
    if (_closed || _remoteIp == null || _remotePort <= 0 || _dtmfPayloadType < 0) {
      return;
    }
    final code = const <String, int>{
      '0': 0,
      '1': 1,
      '2': 2,
      '3': 3,
      '4': 4,
      '5': 5,
      '6': 6,
      '7': 7,
      '8': 8,
      '9': 9,
      '*': 10,
      '#': 11,
      'A': 12,
      'B': 13,
      'C': 14,
      'D': 15,
    }[digit.toUpperCase()];
    if (code == null) {
      return;
    }
    _sendingDtmf = true;
    final startTs = _rtpTimestamp;
    try {
      const durations = <int>[160, 320, 480, 640, 640, 640];
      for (var i = 0; i < durations.length; i++) {
        if (_closed) {
          break;
        }
        final isEnd = i >= 3;
        final payload = Uint8List.fromList(<int>[
          code,
          (isEnd ? 0x80 : 0x00) | 10,
          (durations[i] >> 8) & 0xFF,
          durations[i] & 0xFF,
        ]);
        final pkt = _buildRtpPacket(
          payloadType: _dtmfPayloadType,
          timestamp: startTs,
          marker: i == 0,
          payload: payload,
        );
        unawaited(
          tunnel
              .sendUdp(
                srcPort: localRtpPort,
                dstIp: _remoteIp!,
                dstPort: _remotePort,
                payload: pkt,
              )
              .catchError((Object _) {}),
        );
        rtpTxCount++;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      _rtpTimestamp = (startTs + 640) & 0xFFFFFFFF;
    } finally {
      _sendingDtmf = false;
    }
  }

  void _sendUplinkFrame() {
    if (_closed || _sendingDtmf) {
      return;
    }
    final ip = _remoteIp;
    final port = _remotePort;
    final codec = _codec;
    if (ip == null || port <= 0 || codec == null) {
      return;
    }
    final captured = _audioDev?.readCapture(160);
    final pcm = (_muted || captured == null || captured.length != 160)
        ? Int16List(160)
        : captured;
    final Uint8List payload;
    switch (codec.type) {
      case VoiceCodecType.pcma:
        payload = G711Codec.encodePcma(pcm);
        break;
      case VoiceCodecType.pcmu:
        payload = G711Codec.encodePcmu(pcm);
        break;
      case VoiceCodecType.amr:
        payload = _amrCodec?.encodeRtpPayload(
              pcm,
              mode: codec.amrMode,
              octetAligned: codec.amrOctetAligned,
            ) ??
            Uint8List(0);
        break;
    }
    if (payload.isEmpty) {
      return;
    }
    final packet = _buildRtpPacket(
      payloadType: codec.payloadType,
      timestamp: _rtpTimestamp,
      marker: rtpTxCount == 0,
      payload: payload,
    );
    _rtpTimestamp = (_rtpTimestamp + 160) & 0xFFFFFFFF;
    rtpTxCount++;
    unawaited(
      tunnel
          .sendUdp(
            srcPort: localRtpPort,
            dstIp: ip,
            dstPort: port,
            payload: packet,
          )
          .catchError((Object _) {}),
    );
  }

  void _onUdpPacket(InternetAddress srcIp, int srcPort, Uint8List packet) {
    if (_closed || packet.length < 12) {
      return;
    }
    if ((packet[0] >> 6) != 2) {
      return;
    }
    var offset = 12 + (packet[0] & 0x0F) * 4;
    if (offset > packet.length) {
      return;
    }
    if ((packet[0] & 0x10) != 0) {
      if (offset + 4 > packet.length) {
        return;
      }
      final extWords = (packet[offset + 2] << 8) | packet[offset + 3];
      offset += 4 + extWords * 4;
      if (offset > packet.length) {
        return;
      }
    }
    var end = packet.length;
    if ((packet[0] & 0x20) != 0) {
      final pad = packet.last;
      if (pad == 0 || pad > end - offset) {
        return;
      }
      end -= pad;
    }
    if (offset >= end) {
      return;
    }
    final pt = packet[1] & 0x7F;
    final codec = _codec;
    if (codec == null || pt != codec.payloadType) {
      return;
    }
    rtpRxCount++;
    if (!_firstRxNotified) {
      _firstRxNotified = true;
      onFirstRtpReceived?.call();
    }
    final rtpPayload = Uint8List.sublistView(packet, offset, end);
    final List<Int16List> pcmFrames;
    switch (codec.type) {
      case VoiceCodecType.pcma:
        pcmFrames = _split160(G711Codec.decodePcma(rtpPayload));
        break;
      case VoiceCodecType.pcmu:
        pcmFrames = _split160(G711Codec.decodePcmu(rtpPayload));
        break;
      case VoiceCodecType.amr:
        pcmFrames = _amrCodec?.decodeRtpPayload(
              rtpPayload,
              octetAligned: codec.amrOctetAligned,
            ) ??
            const <Int16List>[];
        break;
    }
    for (final frame in pcmFrames) {
      audioRxFrames++;
      for (var i = 0; i < frame.length; i++) {
        final amp = frame[i].abs();
        if (amp > audioMaxPeak) {
          audioMaxPeak = amp;
        }
      }
      _audioDev?.writePlayback(frame);
    }
    if (rtpRxCount == 1 || rtpRxCount % 25 == 0) {
      onStatsUpdated?.call();
    }
  }

  static List<Int16List> _split160(Int16List pcm) {
    if (pcm.isEmpty) {
      return const <Int16List>[];
    }
    final frames = <Int16List>[];
    for (var offset = 0; offset + 160 <= pcm.length; offset += 160) {
      frames.add(Int16List.sublistView(pcm, offset, offset + 160));
    }
    return frames;
  }

  Uint8List _buildRtpPacket({
    required int payloadType,
    required int timestamp,
    required bool marker,
    required Uint8List payload,
  }) {
    final packet = Uint8List(12 + payload.length);
    packet[0] = 0x80;
    packet[1] = (marker ? 0x80 : 0x00) | (payloadType & 0x7F);
    final seq = _rtpSeq & 0xFFFF;
    _rtpSeq = (_rtpSeq + 1) & 0xFFFF;
    packet[2] = (seq >> 8) & 0xFF;
    packet[3] = seq & 0xFF;
    packet[4] = (timestamp >> 24) & 0xFF;
    packet[5] = (timestamp >> 16) & 0xFF;
    packet[6] = (timestamp >> 8) & 0xFF;
    packet[7] = timestamp & 0xFF;
    packet[8] = (_ssrc >> 24) & 0xFF;
    packet[9] = (_ssrc >> 16) & 0xFF;
    packet[10] = (_ssrc >> 8) & 0xFF;
    packet[11] = _ssrc & 0xFF;
    packet.setRange(12, packet.length, payload);
    return packet;
  }

  void close() {
    if (_closed) {
      return;
    }
    _closed = true;
    _uplinkTimer?.cancel();
    _uplinkTimer = null;
    tunnel.unregisterUdpListener(localRtpPort);
    _audioDev?.close();
    _audioDev = null;
    _amrCodec?.dispose();
    _amrCodec = null;
  }
}
