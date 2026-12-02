import 'dart:convert';
import 'dart:typed_data';
import '../models/track.dart';

/// Parses `.lrc` (standard & Enhanced LRC), `.srt`, `.vtt`, and plain unsynced lyrics.
/// Handles UTF-8 (with/without BOM), UTF-16LE/BE, and Latin-1/legacy byte encodings.
class LrcParser {
  static final RegExp _lrcTimeTagRegex =
      RegExp(r'\[(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?\]');
  static final RegExp _enhancedInlineTagRegex =
      RegExp(r'<\d{1,3}:\d{2}(?:[.:]\d{1,3})?>');
  static final RegExp _lrcMetaTagRegex =
      RegExp(r'^\[(ti|ar|al|by|offset|re|ve|length):.*\]$', caseSensitive: false);
  static final RegExp _srtTimeRangeRegex = RegExp(
    r'(\d{1,2}:)?(\d{2}):(\d{2})[,.](\d{3})\s*-->\s*(\d{1,2}:)?(\d{2}):(\d{2})[,.](\d{3})',
  );

  /// Parses raw lyric text (`.lrc`, `.srt`, `.vtt`, or plain unsynced text).
  /// If [fallbackDuration] is provided and the text has no timestamps, lines are
  /// evenly distributed across [fallbackDuration] so unsynced lyrics still display & scroll.
  static List<LyricLine> parse(
    String rawText, {
    Duration fallbackDuration = const Duration(minutes: 3, seconds: 30),
  }) {
    final normalized = rawText.replaceAll('\uFEFF', '').replaceAll('\u0000', '').trim();
    if (normalized.isEmpty) return const [];

    // 1. Try SRT / WebVTT subtitle cue format if `-->` is present
    if (normalized.contains('-->')) {
      final srtLines = _parseSrtOrVtt(normalized);
      if (srtLines.isNotEmpty) return srtLines;
    }

    // 2. Try standard / Enhanced LRC format
    final lrcLines = _parseLrcLines(normalized);
    if (lrcLines.isNotEmpty) return lrcLines;

    // 3. Fallback: Plain unsynced multi-line lyrics (common in iTunes ©lyr & ID3v2 USLT)
    return _parsePlainUnsyncedLyrics(normalized, fallbackDuration);
  }

  static List<LyricLine> _parseLrcLines(String normalized) {
    final lines = const LineSplitter().convert(normalized);
    final parsedEntries = <int, List<String>>{};
    int offsetMs = 0;

    for (final rawLine in lines) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;

      // Check [offset:...] tag (in milliseconds)
      final lower = line.toLowerCase();
      if (lower.startsWith('[offset:') && line.endsWith(']')) {
        final val = int.tryParse(line.substring(8, line.length - 1).trim());
        if (val != null) offsetMs = val;
        continue;
      }
      if (_lrcMetaTagRegex.hasMatch(line)) continue;

      final matches = _lrcTimeTagRegex.allMatches(line).toList();
      if (matches.isEmpty) continue;

      // Strip both [mm:ss.xx] line tags and <mm:ss.xx> Enhanced LRC karaoke tags
      final lyricText = line
          .replaceAll(_lrcTimeTagRegex, '')
          .replaceAll(_enhancedInlineTagRegex, '')
          .trim();
      if (lyricText.isEmpty) continue;

      for (final match in matches) {
        final minutes = int.tryParse(match.group(1) ?? '0') ?? 0;
        final seconds = int.tryParse(match.group(2) ?? '0') ?? 0;
        final fracRaw = match.group(3) ?? '0';
        int milliseconds = 0;
        if (fracRaw.length == 1) {
          milliseconds = (int.tryParse(fracRaw) ?? 0) * 100;
        } else if (fracRaw.length == 2) {
          milliseconds = (int.tryParse(fracRaw) ?? 0) * 10;
        } else {
          milliseconds =
              int.tryParse(fracRaw.padRight(3, '0').substring(0, 3)) ?? 0;
        }

        final totalMs =
            ((minutes * 60 + seconds) * 1000 + milliseconds - offsetMs)
                .clamp(0, 36000000);
        parsedEntries.putIfAbsent(totalMs, () => []).add(lyricText);
      }
    }

    if (parsedEntries.isEmpty) return const [];

    final sortedKeys = parsedEntries.keys.toList()..sort();
    final result = <LyricLine>[];

    for (final ms in sortedKeys) {
      final texts = parsedEntries[ms]!;
      result.add(
        LyricLine(
          timestamp: Duration(milliseconds: ms),
          text: texts.first,
          translation: texts.length > 1 ? texts.sublist(1).join(' / ') : null,
        ),
      );
    }

    return result;
  }

  static List<LyricLine> _parseSrtOrVtt(String normalized) {
    final lines = const LineSplitter().convert(normalized);
    final result = <LyricLine>[];
    Duration? activeStart;
    final buffer = <String>[];

    void flushCue() {
      if (activeStart != null && buffer.isNotEmpty) {
        final cleaned = buffer
            .map((e) => e.replaceAll(RegExp(r'<[^>]+>'), '').trim())
            .where((e) => e.isNotEmpty)
            .toList();
        if (cleaned.isNotEmpty) {
          result.add(
            LyricLine(
              timestamp: activeStart!,
              text: cleaned.first,
              translation: cleaned.length > 1 ? cleaned.sublist(1).join(' / ') : null,
            ),
          );
        }
      }
      activeStart = null;
      buffer.clear();
    }

    for (final raw in lines) {
      final line = raw.trim();
      if (line.isEmpty) {
        flushCue();
        continue;
      }
      if (line == 'WEBVTT') continue;

      final match = _srtTimeRangeRegex.firstMatch(line);
      if (match != null) {
        flushCue();
        final hoursStr = (match.group(1) ?? '0:').replaceAll(':', '');
        final hours = int.tryParse(hoursStr) ?? 0;
        final mins = int.tryParse(match.group(2) ?? '0') ?? 0;
        final secs = int.tryParse(match.group(3) ?? '0') ?? 0;
        final ms = int.tryParse(match.group(4) ?? '0') ?? 0;
        activeStart = Duration(
          hours: hours,
          minutes: mins,
          seconds: secs,
          milliseconds: ms,
        );
        continue;
      }

      if (activeStart != null) {
        buffer.add(line);
      }
    }
    flushCue();
    result.sort((a, b) => a.timestamp.compareTo(b.timestamp));
    return result;
  }

  static List<LyricLine> _parsePlainUnsyncedLyrics(
    String normalized,
    Duration fallbackDuration,
  ) {
    final rawLines = const LineSplitter().convert(normalized);
    final cleanLines = <String>[];
    for (final r in rawLines) {
      final trimmed = r
          .replaceAll(_enhancedInlineTagRegex, '')
          .replaceAll(_lrcTimeTagRegex, '')
          .trim();
      if (trimmed.isNotEmpty && !_lrcMetaTagRegex.hasMatch(trimmed)) {
        cleanLines.add(trimmed);
      }
    }
    if (cleanLines.isEmpty) return const [];

    final totalMs = fallbackDuration.inMilliseconds.clamp(15000, 3600000);
    final stepMs = (totalMs / cleanLines.length).round().clamp(1500, 12000);
    final result = <LyricLine>[];
    for (int i = 0; i < cleanLines.length; i++) {
      result.add(
        LyricLine(
          timestamp: Duration(milliseconds: i * stepMs),
          text: cleanLines[i],
        ),
      );
    }
    return result;
  }

  /// Decodes raw lyric bytes (UTF-8 BOM, UTF-16LE/BE BOM, UTF-8, or Latin-1 fallback)
  /// and parses into [LyricLine]s.
  static List<LyricLine> parseBytes(
    List<int> bytes, {
    Duration fallbackDuration = const Duration(minutes: 3, seconds: 30),
  }) {
    if (bytes.isEmpty) return const [];
    final content = decodeTextBytes(bytes);
    return parse(content, fallbackDuration: fallbackDuration);
  }

  /// Decodes text bytes handling UTF-8 BOM, UTF-16LE/BE BOM, UTF-8, and fallback.
  static String decodeTextBytes(List<int> bytes) {
    if (bytes.isEmpty) return '';
    final u8 = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);

    // UTF-8 BOM: EF BB BF
    if (u8.length >= 3 && u8[0] == 0xEF && u8[1] == 0xBB && u8[2] == 0xBF) {
      return utf8.decode(u8.sublist(3), allowMalformed: true);
    }
    // UTF-16LE BOM: FF FE
    if (u8.length >= 2 && u8[0] == 0xFF && u8[1] == 0xFE) {
      return _decodeUtf16(u8.sublist(2), Endian.little);
    }
    // UTF-16BE BOM: FE FF
    if (u8.length >= 2 && u8[0] == 0xFE && u8[1] == 0xFF) {
      return _decodeUtf16(u8.sublist(2), Endian.big);
    }

    // Heuristic UTF-16LE without BOM (every odd byte is 0x00 for ASCII tags like `[00:`)
    if (u8.length >= 6 && u8[1] == 0x00 && u8[3] == 0x00) {
      return _decodeUtf16(u8, Endian.little);
    }

    try {
      return utf8.decode(u8, allowMalformed: false);
    } catch (_) {
      return latin1.decode(u8, allowInvalid: true);
    }
  }

  static String _decodeUtf16(Uint8List bytes, Endian endian) {
    if (bytes.length < 2) return '';
    final bd = ByteData.sublistView(bytes);
    final codeUnits = <int>[];
    for (int i = 0; i + 1 < bytes.length; i += 2) {
      final unit = bd.getUint16(i, endian);
      if (unit != 0) codeUnits.add(unit);
    }
    return String.fromCharCodes(codeUnits);
  }
}
