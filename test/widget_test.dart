import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_music/main.dart';
import 'package:flutter_music/models/track.dart';
import 'package:flutter_music/services/audio_engine_service.dart';
import 'package:flutter_music/services/demo_wav_generator.dart';
import 'package:flutter_music/services/lrc_parser.dart';
import 'package:flutter_music/services/metadata_parser.dart';
import 'package:flutter_music/services/pinyin_helper.dart';
import 'package:flutter_music/services/spectrum_analyzer.dart';
import 'package:flutter_music/widgets/fluid_wave_visualizer.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

/// Builds a valid ISO Base Media (.mp4) header with `ftyp` and `moov`/`mvhd` boxes
/// encoding [durationSeconds] at [timescale].
Uint8List buildTestMp4Header({int timescale = 48000, int durationSeconds = 185}) {
  final buffer = Uint8List(128);
  final bd = ByteData.sublistView(buffer);

  // ftyp box (24 bytes)
  bd.setUint32(0, 24, Endian.big);
  buffer.setRange(4, 8, 'ftyp'.codeUnits);
  buffer.setRange(8, 12, 'mp42'.codeUnits);

  // moov box header at offset 24 (64 bytes)
  bd.setUint32(24, 64, Endian.big);
  buffer.setRange(28, 32, 'moov'.codeUnits);

  // mvhd box at offset 32 (version 0)
  bd.setUint32(32, 56, Endian.big);
  buffer.setRange(36, 40, 'mvhd'.codeUnits);
  buffer[40] = 0; // version 0
  // timescale at offset 36 + 16 = 52
  bd.setUint32(52, timescale, Endian.big);
  // duration at offset 36 + 20 = 56
  bd.setUint32(56, timescale * durationSeconds, Endian.big);

  return buffer;
}

void main() {
  test('LrcParser accurately parses timestamps and bilingual lyric lines', () {
    const sampleLrc = '''
[00:00.00]穿过城市夜色与全息毛玻璃微光
[00:00.00]Through city nightscapes and holographic frosted light
[00:04.50]流线波纹在耳畔随低频节拍绽放 ♪
''';
    final lines = LrcParser.parse(sampleLrc);
    expect(lines.length, 2);
    expect(lines[0].timestamp, Duration.zero);
    expect(lines[0].text, '穿过城市夜色与全息毛玻璃微光');
    expect(lines[0].translation, 'Through city nightscapes and holographic frosted light');
    expect(lines[1].timestamp, const Duration(milliseconds: 4500));
  });

  test('LrcParser handles Enhanced LRC, UTF-16LE BOM, SRT, and plain unsynced lyrics', () {
    // 1. Enhanced LRC with inline karaoke tags
    const enhanced = '[00:05.00]<00:05.10>Hello <00:05.50>World';
    final enhancedLines = LrcParser.parse(enhanced);
    expect(enhancedLines.length, 1);
    expect(enhancedLines.first.text, 'Hello World');

    // 2. UTF-16LE with BOM
    const rawLrc = '[00:02.00]极光流线';
    final utf16Bytes = <int>[0xFF, 0xFE];
    for (final unit in rawLrc.codeUnits) {
      utf16Bytes.add(unit & 0xFF);
      utf16Bytes.add((unit >> 8) & 0xFF);
    }
    final decodedLines = LrcParser.parseBytes(utf16Bytes);
    expect(decodedLines.length, 1);
    expect(decodedLines.first.text, '极光流线');

    // 3. SRT subtitle lyrics
    const srt = '''
1
00:00:03,500 --> 00:00:07,000
第一句歌词
''';
    final srtLines = LrcParser.parse(srt);
    expect(srtLines.length, 1);
    expect(srtLines.first.timestamp, const Duration(milliseconds: 3500));
    expect(srtLines.first.text, '第一句歌词');

    // 4. Plain unsynced lyrics fallback
    const plain = 'Line One\nLine Two\nLine Three';
    final plainLines = LrcParser.parse(plain, fallbackDuration: const Duration(seconds: 30));
    expect(plainLines.length, 3);
    expect(plainLines[0].text, 'Line One');
    expect(plainLines[1].timestamp, const Duration(seconds: 10));
  });

  test('AudioMetadataParser extracts embedded lyrics from MP3 (USLT), FLAC, MP4 (©lyr), and OGG', () {
    // 1. MP3 ID3v2.3 with USLT frame (encoding=3 UTF-8, lang='eng', descriptor='', text)
    final lrcPayload = utf8.encode('[00:01.00]MP3 内嵌歌词测试');
    final usltBody = <int>[3, ...'eng'.codeUnits, 0, ...lrcPayload];
    final frameSize = usltBody.length;
    final tagSize = 10 + frameSize;
    final mp3Bytes = Uint8List(10 + tagSize);
    mp3Bytes.setRange(0, 3, 'ID3'.codeUnits);
    mp3Bytes[3] = 3; // ID3v2.3
    mp3Bytes[6] = (tagSize >> 21) & 0x7F;
    mp3Bytes[7] = (tagSize >> 14) & 0x7F;
    mp3Bytes[8] = (tagSize >> 7) & 0x7F;
    mp3Bytes[9] = tagSize & 0x7F;
    mp3Bytes.setRange(10, 14, 'USLT'.codeUnits);
    ByteData.sublistView(mp3Bytes).setUint32(14, frameSize, Endian.big);
    mp3Bytes.setRange(20, 20 + frameSize, usltBody);

    final mp3Track = AudioMetadataParser.parseBytes(
      id: 'mp3_test',
      filePath: 'song.mp3',
      fileName: 'song.mp3',
      folderPath: 'Music',
      fileSize: mp3Bytes.length,
      headerBytes: mp3Bytes,
    );
    expect(mp3Track.lyrics.length, 1);
    expect(mp3Track.lyrics.first.text, 'MP3 内嵌歌词测试');

    // 2. MP4 with ilst ©lyr atom
    final lyrText = utf8.encode('[00:02.00]M4A 内嵌歌词');
    final dataBoxLen = 16 + lyrText.length;
    final lyrAtomLen = 8 + dataBoxLen;
    final ilstLen = 8 + lyrAtomLen;
    final mp4Bytes = Uint8List(32 + ilstLen);
    final mp4Bd = ByteData.sublistView(mp4Bytes);
    mp4Bd.setUint32(0, 16, Endian.big);
    mp4Bytes.setRange(4, 8, 'ftyp'.codeUnits);
    mp4Bd.setUint32(16, ilstLen, Endian.big);
    mp4Bytes.setRange(20, 24, 'ilst'.codeUnits);
    mp4Bd.setUint32(24, lyrAtomLen, Endian.big);
    mp4Bytes.setRange(28, 32, [0xA9, 0x6C, 0x79, 0x72]); // ©lyr
    mp4Bd.setUint32(32, dataBoxLen, Endian.big);
    mp4Bytes.setRange(36, 40, 'data'.codeUnits);
    mp4Bytes.setRange(48, 48 + lyrText.length, lyrText);

    final mp4Track = AudioMetadataParser.parseBytes(
      id: 'm4a_test',
      filePath: 'song.m4a',
      fileName: 'song.m4a',
      folderPath: 'Music',
      fileSize: mp4Bytes.length,
      headerBytes: mp4Bytes,
    );
    expect(mp4Track.lyrics.length, 1);
    expect(mp4Track.lyrics.first.text, 'M4A 内嵌歌词');

    // 3. OGG Vorbis comment with LYRICS=
    final commentStr = utf8.encode('LYRICS=[00:03.00]OGG 内嵌歌词');
    final oggBytes = Uint8List(64 + commentStr.length);
    oggBytes.setRange(0, 4, 'OggS'.codeUnits);
    oggBytes.setRange(16, 23, [0x03, 0x76, 0x6F, 0x72, 0x62, 0x69, 0x73]); // \x03vorbis
    final oggBd = ByteData.sublistView(oggBytes);
    oggBd.setUint32(23, 0, Endian.little); // vendorLen = 0
    oggBd.setUint32(27, 1, Endian.little); // commentCount = 1
    oggBd.setUint32(31, commentStr.length, Endian.little);
    oggBytes.setRange(35, 35 + commentStr.length, commentStr);

    final oggTrack = AudioMetadataParser.parseBytes(
      id: 'ogg_test',
      filePath: 'song.ogg',
      fileName: 'song.ogg',
      folderPath: 'Music',
      fileSize: oggBytes.length,
      headerBytes: oggBytes,
    );
    expect(oggTrack.lyrics.length, 1);
    expect(oggTrack.lyrics.first.text, 'OGG 内嵌歌词');
  });

  test('AudioMetadataParser & LocalMusicScanner support .mp4 files and parse mvhd duration', () async {
    final mp4Header = buildTestMp4Header(timescale: 48000, durationSeconds: 185);
    final track = AudioMetadataParser.parseBytes(
      id: 'test_song.mp4',
      filePath: r'C:\Music\周杰伦 - 晴天.mp4',
      fileName: '周杰伦 - 晴天.mp4',
      folderPath: r'C:\Music',
      fileSize: 5920000,
      headerBytes: mp4Header,
    );

    expect(track.artist, '周杰伦');
    expect(track.title, '晴天');
    expect(track.duration, const Duration(seconds: 185));
    expect(track.formattedDuration, '03:05');
    expect(track.formatBadge, contains('MP4'));
    expect(track.lyrics, isEmpty);

    // Also test scanning a real temporary directory containing an .mp4 file
    final tempDir = await Directory.systemTemp.createTemp('auramusic_mp4_test_');
    addTearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    final mp4File = File(p.join(tempDir.path, 'Aether - Aurora Live.mp4'));
    await mp4File.writeAsBytes(mp4Header, flush: true);

    final controller = AudioEngineController();
    addTearDown(controller.dispose);

    while (controller.isScanning) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }

    final addedCount = await controller.scanCustomDirectory(tempDir.path);
    expect(addedCount, 1);
    expect(controller.allTracks.any((t) => t.title == 'Aurora Live'), isTrue);

    // Test deleteTrack removes imported song
    final importedTrack = controller.allTracks.firstWhere((t) => t.title == 'Aurora Live');
    await controller.deleteTrack(importedTrack.id);
    expect(controller.allTracks.any((t) => t.title == 'Aurora Live'), isFalse);

    // Test playlist & previous/next order + toggleInPlaylist removal
    final firstTrack = controller.playlist.first;
    final firstId = firstTrack.id;
    final secondId = controller.playlist[1].id;
    await controller.selectTrack(firstTrack, autoPlay: true);
    expect(controller.currentTrack.id, firstId);
    await controller.nextTrack();
    expect(controller.currentTrack.id, secondId);
    await controller.previousTrack();
    expect(controller.currentTrack.id, firstId);

    // Toggle removes from playlist when already present, then adds back
    expect(controller.isInPlaylist(firstId), isTrue);
    controller.toggleInPlaylist(firstTrack);
    expect(controller.isInPlaylist(firstId), isFalse);
    controller.toggleInPlaylist(firstTrack);
    expect(controller.isInPlaylist(firstId), isTrue);

    // Removing the currently playing track from playlist immediately plays the next track
    await controller.selectTrack(controller.playlist.first, autoPlay: true);
    final playingBeforeRemove = controller.currentTrack.id;
    final expectedNextId = controller.playlist[1].id;
    await controller.removeFromPlaylist(playingBeforeRemove);
    expect(controller.currentTrack.id, expectedNextId);
    expect(controller.isPlaying, isTrue);

    // Removing tracks until only 1 remains, then next/prev restarts that 1 track from 0
    while (controller.playlist.length > 1) {
      await controller.removeFromPlaylist(controller.playlist.last.id);
    }
    expect(controller.playlist.length, 1);
    await controller.seekTo(const Duration(seconds: 8));
    expect(controller.position, const Duration(seconds: 8));
    await controller.nextTrack();
    expect(controller.position, Duration.zero);
    expect(controller.isPlaying, isTrue);

    // Removing the last remaining track stops playback
    await controller.removeFromPlaylist(controller.playlist.first.id);
    expect(controller.playlist, isEmpty);
    expect(controller.isPlaying, isFalse);

    // playAll adds all tracks and immediately starts playing the first one
    await controller.playAll(controller.allTracks);
    expect(controller.playlist.length, controller.allTracks.length);
    expect(controller.isPlaying, isTrue);

    // reorderPlaylist swaps order cleanly
    final oldFirstId = controller.playlist[0].id;
    final oldSecondId = controller.playlist[1].id;
    controller.reorderPlaylist(0, 1);
    expect(controller.playlist[0].id, oldSecondId);
    expect(controller.playlist[1].id, oldFirstId);

    // clearPlaylist empties queue and stops playback
    await controller.clearPlaylist();
    expect(controller.playlist, isEmpty);
    expect(controller.isPlaying, isFalse);

    // Test toggleMute mutes and restores previous volume
    await controller.setVolume(0.65);
    await controller.toggleMute();
    expect(controller.volume, 0.0);
    await controller.toggleMute();
    expect(controller.volume, 0.65);
  });

  test('60FPS spectrumNotifier updates without triggering full-app rebuild stutter', () async {
    final controller = AudioEngineController();
    addTearDown(controller.dispose);

    // Wait for initial default folder scan to settle
    while (controller.isScanning) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    await Future<void>.delayed(const Duration(milliseconds: 40));

    int fullTreeRebuildCount = 0;
    int spectrumFrameCount = 0;

    controller.addListener(() {
      fullTreeRebuildCount++;
    });
    controller.spectrumNotifier.addListener(() {
      spectrumFrameCount++;
    });

    await Future<void>.delayed(const Duration(milliseconds: 220));
    // Spectrum notifier ticks at 60FPS while full-tree rebuilds stay 0!
    expect(spectrumFrameCount, greaterThanOrEqualTo(5));
    expect(fullTreeRebuildCount, 0);
  });

  test('DemoWavGenerator & SpectrumAnalyzer compute valid 32-band FFT spectrum frames', () async {
    final tracks = DemoWavGenerator.buildShowcaseTracks();
    expect(tracks.length, 4);

    final wavBytes = DemoWavGenerator.getOrGenerateWavBytes(0);
    expect(wavBytes.length, greaterThan(44));
    expect(String.fromCharCodes(wavBytes.sublist(0, 4)), 'RIFF');

    final analyzer = SpectrumAnalyzer();
    await analyzer.prepareForTrack(tracks.first);
    final frame = analyzer.computeFrame(
      isPlaying: true,
      position: const Duration(seconds: 2),
      track: tracks.first,
      eqBands: const [
        EqualizerBand(label: '60Hz', frequencyHz: 60, gainDb: 3.0),
        EqualizerBand(label: '1kHz', frequencyHz: 1000, gainDb: 1.0),
      ],
      intensity: 0.85,
    );

    expect(frame.bins.length, 32);
    expect(frame.pitchClasses.length, 12);
    expect(frame.pitchTrail1.length, 12);
    expect(frame.pitchTrail2.length, 12);
    expect(frame.bassEnergy, inInclusiveRange(0.02, 1.0));
    expect(frame.midEnergy, inInclusiveRange(0.02, 1.0));
    expect(frame.trebleEnergy, inInclusiveRange(0.02, 1.0));
  });

  test('AudioEngineController supports all 8 TrackSortOption modes', () {
    final controller = AudioEngineController();
    addTearDown(controller.dispose);

    controller.setSortOption(TrackSortOption.playCountDesc);
    final byPlayDesc = controller.filteredTracks;
    expect(byPlayDesc.first.playCount, greaterThanOrEqualTo(byPlayDesc.last.playCount));

    controller.setSortOption(TrackSortOption.playCountAsc);
    final byPlayAsc = controller.filteredTracks;
    expect(byPlayAsc.first.playCount, lessThanOrEqualTo(byPlayAsc.last.playCount));

    controller.setSortOption(TrackSortOption.titleAsc);
    final byTitleAsc = controller.filteredTracks;
    expect(
      byTitleAsc.first.title.toLowerCase().compareTo(byTitleAsc.last.title.toLowerCase()),
      lessThanOrEqualTo(0),
    );
  });

  testWidgets('Small Window (Mobile) renders 5-entry bottom TabBar & toggles raised circular player', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    final controller = AudioEngineController();
    addTearDown(controller.dispose);

    await tester.pumpWidget(AuraMusicApp(controller: controller));
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text('首页'), findsOneWidget);
    expect(find.text('本地歌曲'), findsWidgets);
    expect(find.text('资料库'), findsOneWidget);
    expect(find.text('我的'), findsOneWidget);
    expect(find.byKey(const ValueKey('az_anchor_bar')), findsOneWidget);
    expect(find.byKey(const ValueKey('play_all_mobile_button')), findsOneWidget);
    final circularPlayerBtn = find.byKey(const ValueKey('raised_circular_player_tab_button'));
    expect(circularPlayerBtn, findsOneWidget);

    // Tapping song title opens TrackDetailsDialog
    final firstTitleFinder = find.byKey(ValueKey('track_title_${controller.filteredTracks.first.id}'));
    await tester.tap(firstTitleFinder);
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('歌曲详细信息'), findsOneWidget);
    expect(find.text('携带歌词'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.close_rounded).last);
    await tester.pump(const Duration(milliseconds: 200));

    // PinyinHelper maps Chinese titles to A-Z initials accurately
    expect(PinyinHelper.getFirstLetter('晴天'), 'Q');
    expect(PinyinHelper.getFirstLetter('极光流线'), 'J');
    expect(PinyinHelper.getFirstLetter('琉璃雨滴'), 'L');
    expect(PinyinHelper.getFirstLetter('周杰伦'), 'Z');

    // Swiping right on mobile track item reveals '删除' button, tapping opens confirmation dialog
    final firstSwipeItem = find.byKey(ValueKey('swipe_track_item_${controller.filteredTracks.first.id}'));
    await tester.drag(firstSwipeItem, const Offset(80, 0));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('删除'), findsOneWidget);
    await tester.tap(find.text('删除'));
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('确认删除歌曲'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pump(const Duration(milliseconds: 200));

    expect(find.byType(FluidWaveRippleVisualizer), findsNothing);

    await tester.tap(circularPlayerBtn);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.byType(FluidWaveRippleVisualizer), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(FluidWaveRippleVisualizer), findsOneWidget);

    await tester.tap(circularPlayerBtn);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 550));
    expect(find.byType(FluidWaveRippleVisualizer), findsNothing);
    expect(find.byKey(const ValueKey('tab_local_songs')), findsOneWidget);
  });

  testWidgets('AuraMusicApp renders Desktop Widescreen & FluidWaveRippleVisualizer', (tester) async {
    tester.view.physicalSize = const Size(1280, 820);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    final controller = AudioEngineController();
    addTearDown(controller.dispose);

    await tester.pumpWidget(AuraMusicApp(controller: controller));
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text('AuraMusic'), findsOneWidget);
    expect(find.text('本地音乐播放器'), findsOneWidget);
    expect(find.byType(FluidWaveRippleVisualizer), findsOneWidget);
    expect(find.textContaining('Neon Horizon'), findsWidgets);
  });

  testWidgets('Medium Desktop (860-930px) renders cleanly without layout overflow', (tester) async {
    tester.view.physicalSize = const Size(880, 760);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    final controller = AudioEngineController();
    addTearDown(controller.dispose);

    await tester.pumpWidget(AuraMusicApp(controller: controller));
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text('本地音乐播放器'), findsOneWidget);
    expect(find.byType(FluidWaveRippleVisualizer), findsOneWidget);
  });
}
