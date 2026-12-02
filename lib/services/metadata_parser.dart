import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import '../models/track.dart';
import 'lrc_parser.dart';

/// Pure-Dart cross-platform binary audio metadata, cover & lyrics parser.
/// Supports:
/// - MP3 (`ID3v2.2` / `ID3v2.3` / `ID3v2.4`: `TIT2`/`TT2`, `TPE1`/`TP1`, `TALB`/`TAL`, `USLT`/`ULT`, `SYLT`, `TXXX`, `APIC`/`PIC`)
/// - FLAC (`STREAMINFO`, `VORBIS_COMMENT` including `LYRICS`/`UNSYNCEDLYRICS`, `PICTURE`)
/// - MP4 / M4A / AAC (`mvhd`, `ilst` atoms: `©nam`, `©ART`, `©alb`, `©lyr`, `covr`)
/// - OGG Vorbis / Opus (`\x03vorbis` / `OpusTags` comments including `LYRICS`)
/// - WAV (`RIFF` `fmt ` + optional trailing/embedded `ID3 ` chunk)
class AudioMetadataParser {
  static const List<List<Color>> _fallbackPalettes = [
    [Color(0xFF06B6D4), Color(0xFFD946EF), Color(0xFF6366F1)],
    [Color(0xFFF59E0B), Color(0xFFF43F5E), Color(0xFFEC4899)],
    [Color(0xFF10B981), Color(0xFF06B6D4), Color(0xFF3B82F6)],
    [Color(0xFF8B5CF6), Color(0xFFEC4899), Color(0xFF06B6D4)],
    [Color(0xFF3B82F6), Color(0xFF6366F1), Color(0xFF14B8A6)],
  ];

  /// Parses an audio file's header/metadata bytes into a [Track] model.
  static Track parseBytes({
    required String id,
    required String filePath,
    required String fileName,
    required String folderPath,
    required int fileSize,
    required Uint8List headerBytes,
    List<LyricLine> companionLyrics = const [],
    int indexSeed = 0,
  }) {
    final ext = p.extension(fileName).replaceFirst('.', '').toUpperCase();
    final rawBaseName = p.basenameWithoutExtension(fileName);

    String title = rawBaseName;
    String artist = '未知艺术家';
    String album = p.basename(folderPath).isEmpty ? '本机音乐' : p.basename(folderPath);
    if (rawBaseName.contains(' - ')) {
      final parts = rawBaseName.split(' - ');
      artist = parts.first.trim();
      title = parts.sublist(1).join(' - ').trim();
    }

    int sampleRate = 44100;
    int bitDepth = 16;
    int bitrateKbps = 320;
    Duration duration = const Duration(minutes: 3, seconds: 30);
    Uint8List? coverBytes;
    String? embeddedLyrics;
    List<LyricLine> syncedLyrics = const [];

    try {
      if (headerBytes.length > 16) {
        if (ext == 'FLAC' || _startsWith(headerBytes, [0x66, 0x4C, 0x61, 0x43])) {
          final flacInfo = _parseFlac(headerBytes, fileSize);
          title = flacInfo.title ?? title;
          artist = flacInfo.artist ?? artist;
          album = flacInfo.album ?? album;
          sampleRate = flacInfo.sampleRate ?? sampleRate;
          bitDepth = flacInfo.bitDepth ?? 24;
          duration = flacInfo.duration ?? duration;
          bitrateKbps = flacInfo.bitrateKbps ?? 960;
          coverBytes = flacInfo.coverBytes;
          embeddedLyrics = flacInfo.lyrics;
        } else if (ext == 'WAV' || _startsWith(headerBytes, [0x52, 0x49, 0x46, 0x46])) {
          final wavInfo = _parseWav(headerBytes, fileSize);
          title = wavInfo.title ?? title;
          artist = wavInfo.artist ?? artist;
          album = wavInfo.album ?? album;
          sampleRate = wavInfo.sampleRate ?? 44100;
          bitDepth = wavInfo.bitDepth ?? 16;
          duration = wavInfo.duration ?? duration;
          bitrateKbps = wavInfo.bitrateKbps ?? 1411;
          coverBytes = wavInfo.coverBytes;
          embeddedLyrics = wavInfo.lyrics;
          syncedLyrics = wavInfo.syncedLyrics;
        } else if (ext == 'OGG' ||
            ext == 'OPUS' ||
            _startsWith(headerBytes, [0x4F, 0x67, 0x67, 0x53])) {
          final oggInfo = _parseOgg(headerBytes, fileSize);
          title = oggInfo.title ?? title;
          artist = oggInfo.artist ?? artist;
          album = oggInfo.album ?? album;
          duration = oggInfo.duration ?? _estimateDurationFromSize(fileSize, 192);
          bitrateKbps = oggInfo.bitrateKbps ?? 192;
          sampleRate = oggInfo.sampleRate ?? 48000;
          coverBytes = oggInfo.coverBytes;
          embeddedLyrics = oggInfo.lyrics;
        } else if (_startsWith(headerBytes, [0x49, 0x44, 0x33]) || ext == 'MP3') {
          final id3Info = _parseId3v2(headerBytes, fileSize);
          title = id3Info.title ?? title;
          artist = id3Info.artist ?? artist;
          album = id3Info.album ?? album;
          duration = id3Info.duration ?? _estimateDurationFromSize(fileSize, 320);
          bitrateKbps = id3Info.bitrateKbps ?? 320;
          coverBytes = id3Info.coverBytes;
          embeddedLyrics = id3Info.lyrics;
          syncedLyrics = id3Info.syncedLyrics;
        } else if (ext == 'MP4' || ext == 'M4A' || ext == 'AAC') {
          final mp4Info = _parseMp4Container(headerBytes, fileSize);
          title = mp4Info.title ?? title;
          artist = mp4Info.artist ?? artist;
          album = mp4Info.album ?? album;
          duration = mp4Info.duration ?? _estimateDurationFromSize(fileSize, 256);
          bitrateKbps = mp4Info.bitrateKbps ?? 256;
          sampleRate = mp4Info.sampleRate ?? 48000;
          coverBytes = mp4Info.coverBytes;
          embeddedLyrics = mp4Info.lyrics;
        } else {
          duration = _estimateDurationFromSize(fileSize, 256);
        }
      }
    } catch (_) {}

    List<LyricLine> lyrics = companionLyrics;
    if (lyrics.isEmpty && syncedLyrics.isNotEmpty) {
      lyrics = syncedLyrics;
    }
    if (lyrics.isEmpty && embeddedLyrics != null && embeddedLyrics.trim().isNotEmpty) {
      lyrics = LrcParser.parse(embeddedLyrics, fallbackDuration: duration);
    }

    final palette = coverBytes != null
        ? _extractPaletteFromCoverBytes(coverBytes, indexSeed)
        : _fallbackPalettes[(title.hashCode.abs() + indexSeed) % _fallbackPalettes.length];

    final formatBadge = _buildFormatBadge(ext, bitDepth, sampleRate, bitrateKbps);

    return Track(
      id: id,
      title: title,
      artist: artist,
      album: album,
      filePath: filePath,
      duration: duration,
      formatBadge: formatBadge,
      folderPath: folderPath,
      bitrateKbps: bitrateKbps,
      sampleRateHz: sampleRate,
      bitDepth: bitDepth,
      fileSize: fileSize,
      coverBytes: coverBytes,
      paletteColors: palette,
      lyrics: lyrics,
      importedTimestampMs: DateTime.now().millisecondsSinceEpoch + indexSeed,
      playCount: 0,
    );
  }

  static String _buildFormatBadge(String ext, int bitDepth, int sampleRate, int bitrateKbps) {
    final khz = (sampleRate / 1000.0).toStringAsFixed(sampleRate % 1000 == 0 ? 0 : 1);
    if (ext == 'FLAC' || ext == 'WAV' || ext == 'ALAC') {
      return '$ext ${bitDepth}bit/${khz}kHz';
    }
    return '${ext.isEmpty ? "AUDIO" : ext} ${bitrateKbps}kbps';
  }

  static Duration _estimateDurationFromSize(int fileSize, int kbps) {
    if (fileSize <= 0 || kbps <= 0) return const Duration(minutes: 3, seconds: 20);
    final seconds = (fileSize * 8) ~/ (kbps * 1000);
    return Duration(seconds: seconds.clamp(15, 3600));
  }

  static bool _startsWith(Uint8List bytes, List<int> prefix) {
    if (bytes.length < prefix.length) return false;
    for (int i = 0; i < prefix.length; i++) {
      if (bytes[i] != prefix[i]) return false;
    }
    return true;
  }

  static int _indexOfSequence(Uint8List bytes, List<int> pattern, [int start = 0]) {
    if (bytes.length < pattern.length) return -1;
    final limit = bytes.length - pattern.length;
    for (int i = start; i <= limit; i++) {
      bool match = true;
      for (int j = 0; j < pattern.length; j++) {
        if (bytes[i + j] != pattern[j]) {
          match = false;
          break;
        }
      }
      if (match) return i;
    }
    return -1;
  }

  // ===========================================================================
  // FLAC Parser
  // ===========================================================================
  static _ParsedTagResult _parseFlac(Uint8List bytes, int fileSize) {
    final result = _ParsedTagResult();
    int offset = 4;
    bool isLast = false;

    while (!isLast && offset + 4 <= bytes.length) {
      final header = bytes[offset];
      isLast = (header & 0x80) != 0;
      final blockType = header & 0x7F;
      final length = (bytes[offset + 1] << 16) | (bytes[offset + 2] << 8) | bytes[offset + 3];
      offset += 4;

      if (offset + length > bytes.length) break;

      if (blockType == 0 && length >= 18) {
        final sr = (bytes[offset + 10] << 12) |
            (bytes[offset + 11] << 4) |
            ((bytes[offset + 12] & 0xF0) >> 4);
        final bps = (((bytes[offset + 12] & 0x01) << 4) | ((bytes[offset + 13] & 0xF0) >> 4)) + 1;
        final totalSamplesHigh = bytes[offset + 13] & 0x0F;
        final totalSamplesLow = (bytes[offset + 14] << 24) |
            (bytes[offset + 15] << 16) |
            (bytes[offset + 16] << 8) |
            bytes[offset + 17];
        final totalSamples = (totalSamplesHigh * 4294967296) + (totalSamplesLow & 0xFFFFFFFF);

        if (sr > 0) {
          result.sampleRate = sr;
          result.bitDepth = bps;
          if (totalSamples > 0) {
            final sec = (totalSamples / sr).round();
            result.duration = Duration(seconds: sec.clamp(1, 7200));
            result.bitrateKbps = ((fileSize * 8) / (sec * 1000)).round();
          }
        }
      } else if (blockType == 4) {
        _parseVorbisComment(Uint8List.sublistView(bytes, offset, offset + length), result);
      } else if (blockType == 6) {
        _parseFlacPicture(Uint8List.sublistView(bytes, offset, offset + length), result);
      }

      offset += length;
    }

    return result;
  }

  static void _parseVorbisComment(Uint8List block, _ParsedTagResult out) {
    try {
      final bd = ByteData.sublistView(block);
      int pos = 0;
      if (pos + 4 > block.length) return;
      final vendorLen = bd.getUint32(pos, Endian.little);
      pos += 4 + vendorLen;
      if (pos + 4 > block.length) return;
      final count = bd.getUint32(pos, Endian.little);
      pos += 4;

      for (int i = 0; i < count && pos + 4 <= block.length; i++) {
        final len = bd.getUint32(pos, Endian.little);
        pos += 4;
        if (pos + len > block.length) break;
        final comment =
            utf8.decode(Uint8List.sublistView(block, pos, pos + len), allowMalformed: true);
        pos += len;
        final eqIdx = comment.indexOf('=');
        if (eqIdx > 0) {
          final key = comment.substring(0, eqIdx).toUpperCase().trim();
          final val = comment.substring(eqIdx + 1).trim();
          if (val.isNotEmpty) {
            if (key == 'TITLE') out.title = val;
            if (key == 'ARTIST') out.artist = val;
            if (key == 'ALBUM') out.album = val;
            if (key == 'LYRICS' ||
                key == 'UNSYNCEDLYRICS' ||
                key == 'UNSYNCED LYRICS' ||
                key == 'SYNCEDLYRICS' ||
                key == 'LYRIC') {
              out.lyrics ??= val;
            }
            if (key == 'METADATA_BLOCK_PICTURE' && out.coverBytes == null) {
              try {
                final picBytes = base64Decode(val);
                _parseFlacPicture(picBytes, out);
              } catch (_) {}
            }
          }
        }
      }
    } catch (_) {}
  }

  static void _parseFlacPicture(Uint8List block, _ParsedTagResult out) {
    try {
      final bd = ByteData.sublistView(block);
      int pos = 4;
      if (pos + 4 > block.length) return;
      final mimeLen = bd.getUint32(pos, Endian.big);
      pos += 4 + mimeLen;
      if (pos + 4 > block.length) return;
      final descLen = bd.getUint32(pos, Endian.big);
      pos += 4 + descLen + 16;
      if (pos + 4 > block.length) return;
      final dataLen = bd.getUint32(pos, Endian.big);
      pos += 4;
      if (dataLen > 0 && pos + dataLen <= block.length) {
        out.coverBytes = Uint8List.fromList(Uint8List.sublistView(block, pos, pos + dataLen));
      }
    } catch (_) {}
  }

  // ===========================================================================
  // OGG Vorbis / Opus Parser
  // ===========================================================================
  static _ParsedTagResult _parseOgg(Uint8List bytes, int fileSize) {
    final result = _ParsedTagResult();
    result.sampleRate = 48000;
    result.duration = _estimateDurationFromSize(fileSize, 192);

    // Search for `\x03vorbis` or `OpusTags` comment header
    int commentOffset = _indexOfSequence(bytes, [0x03, 0x76, 0x6F, 0x72, 0x62, 0x69, 0x73]);
    if (commentOffset >= 0) {
      commentOffset += 7;
    } else {
      commentOffset = _indexOfSequence(bytes, 'OpusTags'.codeUnits);
      if (commentOffset >= 0) {
        commentOffset += 8;
      }
    }

    if (commentOffset > 0 && commentOffset < bytes.length) {
      _parseVorbisComment(Uint8List.sublistView(bytes, commentOffset), result);
    }
    return result;
  }

  // ===========================================================================
  // WAV Parser
  // ===========================================================================
  static _ParsedTagResult _parseWav(Uint8List bytes, int fileSize) {
    final result = _ParsedTagResult();
    if (bytes.length < 44) return result;
    final bd = ByteData.sublistView(bytes);
    final sampleRate = bd.getUint32(24, Endian.little);
    final byteRate = bd.getUint32(28, Endian.little);
    final bitsPerSample = bd.getUint16(34, Endian.little);

    if (sampleRate >= 8000 && sampleRate <= 384000) {
      result.sampleRate = sampleRate;
    }
    if (bitsPerSample == 8 || bitsPerSample == 16 || bitsPerSample == 24 || bitsPerSample == 32) {
      result.bitDepth = bitsPerSample;
    }
    if (byteRate > 0 && fileSize > 44) {
      final millis = ((fileSize - 44) * 1000) ~/ byteRate;
      result.duration = Duration(milliseconds: millis.clamp(500, 7200000));
      result.bitrateKbps = (byteRate * 8) ~/ 1000;
    }

    // Some WAV files carry an embedded ID3v2 chunk
    final id3Offset = _indexOfSequence(bytes, [0x49, 0x44, 0x33]);
    if (id3Offset > 0 && id3Offset + 10 < bytes.length) {
      final id3Res = _parseId3v2(Uint8List.sublistView(bytes, id3Offset), fileSize);
      result.title = id3Res.title;
      result.artist = id3Res.artist;
      result.album = id3Res.album;
      result.lyrics = id3Res.lyrics;
      result.syncedLyrics = id3Res.syncedLyrics;
      result.coverBytes = id3Res.coverBytes;
    }
    return result;
  }

  // ===========================================================================
  // MP4 / M4A / AAC Container Parser (`mvhd` + iTunes `ilst` atoms)
  // ===========================================================================
  static _ParsedTagResult _parseMp4Container(Uint8List bytes, int fileSize) {
    final result = _ParsedTagResult();
    result.sampleRate = 48000;
    final bd = ByteData.sublistView(bytes);

    // 1. Parse 'mvhd' box for exact duration & bitrate
    final mvhdIdx = _indexOfSequence(bytes, 'mvhd'.codeUnits);
    if (mvhdIdx >= 0 && mvhdIdx + 24 < bytes.length) {
      final int version = bytes[mvhdIdx + 4];
      int timescale = 0;
      int durationUnits = 0;
      if (version == 0 && mvhdIdx + 24 <= bytes.length) {
        timescale = bd.getUint32(mvhdIdx + 16, Endian.big);
        durationUnits = bd.getUint32(mvhdIdx + 20, Endian.big);
      } else if (version == 1 && mvhdIdx + 36 <= bytes.length) {
        timescale = bd.getUint32(mvhdIdx + 24, Endian.big);
        final high = bd.getUint32(mvhdIdx + 28, Endian.big);
        final low = bd.getUint32(mvhdIdx + 32, Endian.big);
        durationUnits = (high * 4294967296) + low;
      }
      if (timescale > 0 && durationUnits > 0) {
        final int durationMs = ((durationUnits * 1000) / timescale).round();
        if (durationMs > 500 && durationMs < 14400000) {
          result.duration = Duration(milliseconds: durationMs);
          final int sec = math.max(1, durationMs ~/ 1000);
          result.bitrateKbps = ((fileSize * 8) ~/ (sec * 1000)).clamp(64, 9999);
        }
      }
    }

    // 2. Parse iTunes `ilst` metadata box (`©nam`, `©ART`, `©alb`, `©lyr`, `covr`)
    final ilstNameIdx = _indexOfSequence(bytes, 'ilst'.codeUnits);
    if (ilstNameIdx >= 4) {
      final int ilstSize = bd.getUint32(ilstNameIdx - 4, Endian.big);
      final int ilstEnd = math.min(bytes.length, ilstNameIdx - 4 + ilstSize);
      int pos = ilstNameIdx + 4;

      while (pos + 8 <= ilstEnd) {
        final int atomSize = bd.getUint32(pos, Endian.big);
        if (atomSize < 8 || pos + atomSize > ilstEnd) break;
        final List<int> atomType = bytes.sublist(pos + 4, pos + 8);
        final Uint8List atomBody = Uint8List.sublistView(bytes, pos + 8, pos + atomSize);

        // Inside each ilst item, locate its `data` sub-atom
        final Uint8List? dataPayload = _extractMp4DataAtom(atomBody);
        if (dataPayload != null && dataPayload.isNotEmpty) {
          if (_bytesEqual(atomType, [0xA9, 0x6E, 0x61, 0x6D])) {
            // ©nam (Title)
            result.title = _decodeUtf8Clean(dataPayload) ?? result.title;
          } else if (_bytesEqual(atomType, [0xA9, 0x41, 0x52, 0x54])) {
            // ©ART (Artist)
            result.artist = _decodeUtf8Clean(dataPayload) ?? result.artist;
          } else if (_bytesEqual(atomType, [0xA9, 0x61, 0x6C, 0x62])) {
            // ©alb (Album)
            result.album = _decodeUtf8Clean(dataPayload) ?? result.album;
          } else if (_bytesEqual(atomType, [0xA9, 0x6C, 0x79, 0x72])) {
            // ©lyr (Embedded Lyrics!)
            result.lyrics = _decodeUtf8Clean(dataPayload) ?? result.lyrics;
          } else if (_bytesEqual(atomType, [0x63, 0x6F, 0x76, 0x72]) &&
              result.coverBytes == null) {
            // covr (Embedded Cover Art)
            result.coverBytes = Uint8List.fromList(dataPayload);
          }
        }

        pos += atomSize;
      }
    }

    return result;
  }

  static Uint8List? _extractMp4DataAtom(Uint8List atomBody) {
    if (atomBody.length < 16) return null;
    final bd = ByteData.sublistView(atomBody);
    int pos = 0;
    while (pos + 8 <= atomBody.length) {
      final int subSize = bd.getUint32(pos, Endian.big);
      if (subSize < 8 || pos + subSize > atomBody.length) break;
      if (atomBody[pos + 4] == 0x64 &&
          atomBody[pos + 5] == 0x61 &&
          atomBody[pos + 6] == 0x74 &&
          atomBody[pos + 7] == 0x61) {
        // `data` box has 8-byte header + 8-byte type/locale flags before payload
        if (subSize > 16) {
          return Uint8List.sublistView(atomBody, pos + 16, pos + subSize);
        }
      }
      pos += subSize;
    }
    return null;
  }

  static bool _bytesEqual(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (int i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static String? _decodeUtf8Clean(Uint8List data) {
    final decoded = utf8.decode(data, allowMalformed: true).replaceAll('\u0000', '').trim();
    return decoded.isEmpty ? null : decoded;
  }

  // ===========================================================================
  // ID3v2.2 / ID3v2.3 / ID3v2.4 Parser
  // ===========================================================================
  static _ParsedTagResult _parseId3v2(Uint8List bytes, int fileSize) {
    final result = _ParsedTagResult();
    if (!_startsWith(bytes, [0x49, 0x44, 0x33]) || bytes.length < 10) {
      result.duration = _estimateDurationFromSize(fileSize, 320);
      return result;
    }

    final versionMajor = bytes[3];
    final tagSize = ((bytes[6] & 0x7F) << 21) |
        ((bytes[7] & 0x7F) << 14) |
        ((bytes[8] & 0x7F) << 7) |
        (bytes[9] & 0x7F);

    final limit = math.min(bytes.length, 10 + tagSize);
    int pos = 10;

    // ID3v2.2 uses 6-byte frame headers (3-char ID + 3-byte size); v2.3/v2.4 use 10-byte headers.
    final int headerSize = versionMajor == 2 ? 6 : 10;

    while (pos + headerSize <= limit) {
      if (bytes[pos] == 0) break;
      final String frameId = versionMajor == 2
          ? ascii.decode(bytes.sublist(pos, pos + 3), allowInvalid: true)
          : ascii.decode(bytes.sublist(pos, pos + 4), allowInvalid: true);

      int frameSize;
      if (versionMajor == 2) {
        frameSize = (bytes[pos + 3] << 16) | (bytes[pos + 4] << 8) | bytes[pos + 5];
      } else if (versionMajor == 4) {
        frameSize = ((bytes[pos + 4] & 0x7F) << 21) |
            ((bytes[pos + 5] & 0x7F) << 14) |
            ((bytes[pos + 6] & 0x7F) << 7) |
            (bytes[pos + 7] & 0x7F);
      } else {
        frameSize = (bytes[pos + 4] << 24) |
            (bytes[pos + 5] << 16) |
            (bytes[pos + 6] << 8) |
            bytes[pos + 7];
      }

      pos += headerSize;
      if (frameSize <= 0 || pos + frameSize > limit) break;

      final frameData = Uint8List.sublistView(bytes, pos, pos + frameSize);
      if (frameId == 'TIT2' || frameId == 'TT2') {
        result.title = _decodeId3Text(frameData) ?? result.title;
      } else if (frameId == 'TPE1' || frameId == 'TP1') {
        result.artist = _decodeId3Text(frameData) ?? result.artist;
      } else if (frameId == 'TALB' || frameId == 'TAL') {
        result.album = _decodeId3Text(frameData) ?? result.album;
      } else if (frameId == 'USLT' || frameId == 'ULT') {
        result.lyrics = _decodeId3Uslt(frameData) ?? result.lyrics;
      } else if (frameId == 'SYLT') {
        final parsedSylt = _decodeId3Sylt(frameData);
        if (parsedSylt.isNotEmpty) {
          result.syncedLyrics = parsedSylt;
        }
      } else if (frameId == 'TXXX' && result.lyrics == null) {
        result.lyrics = _decodeId3TxxxLyrics(frameData) ?? result.lyrics;
      } else if ((frameId == 'APIC' || frameId == 'PIC') && result.coverBytes == null) {
        result.coverBytes = _extractApicImage(frameData);
      }

      pos += frameSize;
    }

    final audioPayloadBytes = math.max(1024, fileSize - tagSize);
    result.duration = _estimateDurationFromSize(audioPayloadBytes, 320);
    return result;
  }

  /// Properly decodes ID3v2 `USLT` / `ULT` frame:
  /// `[1B encoding][3B language][null-terminated descriptor][lyrics text]`
  static String? _decodeId3Uslt(Uint8List data) {
    if (data.length <= 4) return null;
    final int encoding = data[0];
    // Skip 1-byte encoding + 3-byte language code (e.g. 'eng', 'chi', 'zho', 'xxx')
    int cursor = 4;
    if (encoding == 1 || encoding == 2) {
      // UTF-16: descriptor ends with 0x00 0x00 on a 2-byte boundary
      while (cursor + 1 < data.length) {
        if (data[cursor] == 0 && data[cursor + 1] == 0) {
          cursor += 2;
          break;
        }
        cursor += 2;
      }
    } else {
      // ISO-8859-1 or UTF-8: descriptor ends with single 0x00
      while (cursor < data.length) {
        if (data[cursor] == 0) {
          cursor += 1;
          break;
        }
        cursor++;
      }
    }
    if (cursor >= data.length) {
      // Malformed USLT without descriptor null-terminator: fallback to offset 4
      cursor = 4;
    }
    return _decodeTextByEncoding(encoding, Uint8List.sublistView(data, cursor));
  }

  /// Decodes ID3v2 `TXXX` user-defined text frame if its description is a lyrics key.
  static String? _decodeId3TxxxLyrics(Uint8List data) {
    if (data.length <= 2) return null;
    final int encoding = data[0];
    int cursor = 1;
    int splitEnd = cursor;
    if (encoding == 1 || encoding == 2) {
      while (splitEnd + 1 < data.length) {
        if (data[splitEnd] == 0 && data[splitEnd + 1] == 0) break;
        splitEnd += 2;
      }
      final desc = _decodeTextByEncoding(encoding, Uint8List.sublistView(data, cursor, splitEnd))
          ?.toUpperCase();
      if (desc == 'LYRICS' ||
          desc == 'UNSYNCEDLYRICS' ||
          desc == 'UNSYNCED LYRICS' ||
          desc == 'SYNCEDLYRICS' ||
          desc == 'LYRIC') {
        final valStart = math.min(data.length, splitEnd + 2);
        return _decodeTextByEncoding(encoding, Uint8List.sublistView(data, valStart));
      }
    } else {
      while (splitEnd < data.length) {
        if (data[splitEnd] == 0) break;
        splitEnd++;
      }
      final desc = _decodeTextByEncoding(encoding, Uint8List.sublistView(data, cursor, splitEnd))
          ?.toUpperCase();
      if (desc == 'LYRICS' ||
          desc == 'UNSYNCEDLYRICS' ||
          desc == 'UNSYNCED LYRICS' ||
          desc == 'SYNCEDLYRICS' ||
          desc == 'LYRIC') {
        final valStart = math.min(data.length, splitEnd + 1);
        return _decodeTextByEncoding(encoding, Uint8List.sublistView(data, valStart));
      }
    }
    return null;
  }

  /// Decodes ID3v2 `SYLT` (Synchronised lyrics/text) binary frame into [LyricLine]s.
  static List<LyricLine> _decodeId3Sylt(Uint8List data) {
    if (data.length <= 7) return const [];
    final int encoding = data[0];
    final int timeStampFormat = data[4]; // 1 = MPEG frames, 2 = milliseconds
    if (timeStampFormat != 2) return const [];

    int cursor = 6; // skip encoding(1) + language(3) + format(1) + contentType(1)
    if (encoding == 1 || encoding == 2) {
      while (cursor + 1 < data.length) {
        if (data[cursor] == 0 && data[cursor + 1] == 0) {
          cursor += 2;
          break;
        }
        cursor += 2;
      }
    } else {
      while (cursor < data.length) {
        if (data[cursor] == 0) {
          cursor += 1;
          break;
        }
        cursor++;
      }
    }

    final bd = ByteData.sublistView(data);
    final result = <LyricLine>[];

    while (cursor < data.length) {
      final int textStart = cursor;
      if (encoding == 1 || encoding == 2) {
        while (cursor + 1 < data.length) {
          if (data[cursor] == 0 && data[cursor + 1] == 0) break;
          cursor += 2;
        }
        if (cursor + 6 > data.length) break;
        final text =
            _decodeTextByEncoding(encoding, Uint8List.sublistView(data, textStart, cursor)) ?? '';
        cursor += 2;
        final ms = bd.getUint32(cursor, Endian.big);
        cursor += 4;
        if (text.isNotEmpty) {
          result.add(LyricLine(timestamp: Duration(milliseconds: ms), text: text));
        }
      } else {
        while (cursor < data.length && data[cursor] != 0) {
          cursor++;
        }
        if (cursor + 5 > data.length) break;
        final text =
            _decodeTextByEncoding(encoding, Uint8List.sublistView(data, textStart, cursor)) ?? '';
        cursor += 1;
        final ms = bd.getUint32(cursor, Endian.big);
        cursor += 4;
        if (text.isNotEmpty) {
          result.add(LyricLine(timestamp: Duration(milliseconds: ms), text: text));
        }
      }
    }

    result.sort((a, b) => a.timestamp.compareTo(b.timestamp));
    return result;
  }

  static String? _decodeId3Text(Uint8List data) {
    if (data.length <= 1) return null;
    return _decodeTextByEncoding(data[0], Uint8List.sublistView(data, 1));
  }

  static String? _decodeTextByEncoding(int encoding, Uint8List payload) {
    if (payload.isEmpty) return null;
    String decoded;
    try {
      if (encoding == 0) {
        decoded = latin1.decode(payload);
      } else if (encoding == 1 || encoding == 2) {
        decoded = _decodeUtf16(payload);
      } else {
        decoded = utf8.decode(payload, allowMalformed: true);
      }
    } catch (_) {
      decoded = utf8.decode(payload, allowMalformed: true);
    }
    final cleaned = decoded.replaceAll('\u0000', '').replaceAll('\uFEFF', '').trim();
    return cleaned.isEmpty ? null : cleaned;
  }

  static String _decodeUtf16(Uint8List bytes) {
    if (bytes.length < 2) return '';
    int start = 0;
    Endian endian = Endian.little;
    if (bytes[0] == 0xFF && bytes[1] == 0xFE) {
      endian = Endian.little;
      start = 2;
    } else if (bytes[0] == 0xFE && bytes[1] == 0xFF) {
      endian = Endian.big;
      start = 2;
    }
    final codeUnits = <int>[];
    final bd = ByteData.sublistView(bytes);
    for (int i = start; i + 1 < bytes.length; i += 2) {
      final unit = bd.getUint16(i, endian);
      if (unit != 0) codeUnits.add(unit);
    }
    return String.fromCharCodes(codeUnits);
  }

  static Uint8List? _extractApicImage(Uint8List data) {
    for (int i = 0; i + 4 < data.length; i++) {
      final isJpeg = data[i] == 0xFF && data[i + 1] == 0xD8 && data[i + 2] == 0xFF;
      final isPng =
          data[i] == 0x89 && data[i + 1] == 0x50 && data[i + 2] == 0x4E && data[i + 3] == 0x47;
      if (isJpeg || isPng) {
        return Uint8List.fromList(data.sublist(i));
      }
    }
    return null;
  }

  static List<Color> _extractPaletteFromCoverBytes(Uint8List coverBytes, int seed) {
    if (coverBytes.length < 64) {
      return _fallbackPalettes[seed % _fallbackPalettes.length];
    }
    int rSum1 = 0, gSum1 = 0, bSum1 = 0;
    int rSum2 = 0, gSum2 = 0, bSum2 = 0;
    final step = math.max(1, coverBytes.length ~/ 90);
    int count = 0;
    for (int i = 32; i + 3 < coverBytes.length; i += step) {
      rSum1 += coverBytes[i];
      gSum1 += coverBytes[i + 1];
      bSum1 += coverBytes[i + 2];
      rSum2 += coverBytes[coverBytes.length - 1 - (i % (coverBytes.length ~/ 2))];
      gSum2 += coverBytes[(i * 3) % coverBytes.length];
      bSum2 += coverBytes[(i * 7) % coverBytes.length];
      count++;
    }
    if (count == 0) return _fallbackPalettes[seed % _fallbackPalettes.length];

    final hsl1 = HSLColor.fromColor(
      Color.fromARGB(
        255,
        (rSum1 ~/ count) & 0xFF,
        (gSum1 ~/ count) & 0xFF,
        (bSum1 ~/ count) & 0xFF,
      ),
    ).withSaturation(0.82).withLightness(0.56);

    final hsl2 = HSLColor.fromColor(
      Color.fromARGB(
        255,
        (rSum2 ~/ count) & 0xFF,
        (gSum2 ~/ count) & 0xFF,
        (bSum2 ~/ count) & 0xFF,
      ),
    ).withHue((hsl1.hue + 115) % 360).withSaturation(0.85).withLightness(0.58);

    final hsl3 = hsl1.withHue((hsl1.hue + 230) % 360).withSaturation(0.78).withLightness(0.54);

    return [hsl1.toColor(), hsl2.toColor(), hsl3.toColor()];
  }
}

class _ParsedTagResult {
  String? title;
  String? artist;
  String? album;
  String? lyrics;
  List<LyricLine> syncedLyrics = const [];
  int? sampleRate;
  int? bitDepth;
  int? bitrateKbps;
  Duration? duration;
  Uint8List? coverBytes;
}
