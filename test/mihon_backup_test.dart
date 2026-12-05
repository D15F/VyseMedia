
// Mihon / Tachiyomi backups, folders, source auto-matching, and Vyse Account / Profile sync.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vyse_tv/data/account/account_sync.dart';
import 'package:vyse_tv/data/manga/backup_file_io.dart';
import 'package:vyse_tv/data/manga/manga_folders.dart';
import 'package:vyse_tv/data/manga/manga_library.dart';
import 'package:vyse_tv/data/manga/manga_source_match.dart';
import 'package:vyse_tv/data/manga/mihon_backup.dart';
import 'package:vyse_tv/data/manga/plugin_comics.dart' show chaptersOf;
import 'package:vyse_tv/data/profiles/profiles.dart';
import 'package:vyse_tv/models/manga/manga.dart';
import 'package:vyse_tv/models/manga/manga_chapter.dart';
import 'package:vyse_tv/screens/manga/manga_library_page.dart';

import 'dpad/harness.dart';

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    MangaSourceMatch.debugReset();
    await MangaFavorites.reload();
    await MangaFolders.reload();
    MangaHistory.reload();
  });

  tearDown(() {
    AccountSync.debugSignIn(null);
    MangaSourceMatch.debugReset();
    BackupFileIo.debugPick = null;
    BackupFileIo.debugSave = null;
  });

  group('MihonBackup codec (.tachibk, .proto, .json, .json.gz)', () {
    test('round-trips categories, manga metadata, float32 chapter numbers, and history via gzipped .tachibk', () {
      final encoded = MihonBackup.encode(
        categories: const [
          MihonBackupCategory(name: 'Reading', order: 1, id: 10),
          MihonBackupCategory(name: 'Manhwa', order: 2, id: 25),
        ],
        manga: const [
          MihonBackupManga(
            source: 2499283573021220255,
            url: '/manga/berserk',
            title: 'Berserk',
            author: 'Kentaro Miura',
            artist: 'Studio Gaga',
            description: 'Guts, the Black Swordsman.',
            genres: ['Action', 'Dark Fantasy', 'Seinen'],
            status: 1,
            thumbnailUrl: 'https://cdn.example.com/berserk.jpg',
            dateAdded: 1700000000000,
            categoryRefs: [10],
            favorite: true,
            chapters: [
              MihonBackupChapter(url: '/ch/1', name: 'Chapter 1', read: true, chapterNumber: 1.0, sourceOrder: 2),
              MihonBackupChapter(url: '/ch/1.5', name: 'Chapter 1.5', read: true, chapterNumber: 1.5, sourceOrder: 1),
              MihonBackupChapter(url: '/ch/2', name: 'Chapter 2', read: false, lastPageRead: 11, chapterNumber: 2.0, sourceOrder: 0),
            ],
            history: [
              MihonBackupHistory(url: '/ch/2', lastRead: 1700500000000),
            ],
          ),
          MihonBackupManga(
            source: 99,
            url: '/manga/solo',
            title: 'Solo Leveling',
            genres: ['Manhwa', 'Action'],
            status: 2,
            categoryRefs: [25],
            favorite: false,
            chapters: [
              MihonBackupChapter(url: '/ch/200', name: 'Chapter 200', read: true, chapterNumber: 200.0, sourceOrder: 0),
            ],
          ),
        ],
      );

      // GZip header check
      expect(encoded[0], 0x1F);
      expect(encoded[1], 0x8B);

      final decoded = MihonBackup.decode(encoded);
      expect(decoded.categories.map((c) => c.name).toList(), ['Reading', 'Manhwa']);
      expect(decoded.manga, hasLength(2));

      final berserk = decoded.manga.first;
      expect(berserk.title, 'Berserk');
      expect(berserk.credit, 'Kentaro Miura, Studio Gaga');
      expect(berserk.folderNames, ['Reading']);
      expect(berserk.favorite, isTrue);
      expect(berserk.chapters.map((c) => c.chapterNumber).toList(), [1.0, 1.5, 2.0]);

      final prog = berserk.extractProgress()!;
      expect(prog.chapterNumber, 2.0);
      expect(prog.pageIndex, 11);
      expect(prog.readNumbers, [1.0, 1.5]);
      expect(prog.completedCurrent, isFalse);
      expect(prog.lastReadMs, 1700500000000);

      final solo = decoded.manga[1];
      expect(solo.favorite, isFalse);
      expect(solo.toManga().type, 'Manhwa');
      expect(solo.toManga().status, 'Completed');
      expect(solo.extractProgress()!.completedCurrent, isTrue);
      expect(solo.extractProgress()!.chapterNumber, 200.0);
    });

    test('resolves older Tachiyomi backups where categories map by order without explicit id', () {
      final proto = MihonBackup.encode(
        gzipped: false,
        categories: const [
          MihonBackupCategory(name: 'Completed', order: 5),
          MihonBackupCategory(name: 'Reading', order: 0),
        ],
        manga: const [
          MihonBackupManga(
            source: 1,
            url: '/m/monster',
            title: 'Monster',
            categoryRefs: [5, 0],
          ),
        ],
      );

      final decoded = MihonBackup.decode(proto);
      expect(decoded.categories.map((c) => c.name).toList(), ['Reading', 'Completed']);
      expect(decoded.manga.single.folderNames, ['Completed', 'Reading']);
    });

    test('decodes legacy Tachiyomi v2 JSON (.json.gz)', () {
      final v2 = {
        'version': 2,
        'categories': [
          ['Reading', 0],
          ['Plan to Read', 1],
        ],
        'mangas': [
          {
            'manga': ['/manga/vagabond', 'Vagabond', 12],
            'categories': ['Reading'],
            'chapters': [
              {'u': '/c/1', 'n': 'Chapter 1', 'r': 1, 'l': 0, 'cn': 1},
              {'u': '/c/2', 'n': 'Chapter 2', 'r': 0, 'l': 7, 'cn': 2},
            ],
            'history': [
              ['/c/2', 1710000000000],
            ],
          },
        ],
      };
      final gz = Uint8List.fromList(gzip.encode(utf8.encode(json.encode(v2))));
      final decoded = MihonBackup.decode(gz);
      expect(decoded.categories.map((c) => c.name), ['Reading', 'Plan to Read']);
      expect(decoded.manga.single.title, 'Vagabond');
      expect(decoded.manga.single.folderNames, ['Reading']);
      expect(decoded.manga.single.extractProgress()!.pageIndex, 7);
      expect(decoded.manga.single.extractProgress()!.chapterNumber, 2.0);
    });
  });

  group('MihonBackupService import, merge, export, and chapter matching', () {
    test('imports folders, favorites, and progress, merges re-imports without duplicates, and exports .tachibk', () async {
      final backupBytes = MihonBackup.encode(
        categories: const [
          MihonBackupCategory(name: 'Reading', order: 0, id: 1),
          MihonBackupCategory(name: 'Manhwa', order: 1, id: 2),
        ],
        manga: const [
          MihonBackupManga(
            source: 7,
            url: '/series/vinland-saga',
            title: 'Vinland Saga',
            author: 'Makoto Yukimura',
            categoryRefs: [1],
            chapters: [
              MihonBackupChapter(url: '/c/1', name: 'Chapter 1', read: true, chapterNumber: 1),
              MihonBackupChapter(url: '/c/2', name: 'Chapter 2', read: true, chapterNumber: 2),
            ],
          ),
          MihonBackupManga(
            source: 8,
            url: '/series/omniscient-reader',
            title: 'Omniscient Reader',
            genres: ['Manhwa', 'Fantasy'],
            categoryRefs: [1, 2],
            chapters: [
              MihonBackupChapter(url: '/c/10', name: 'Episode 10', read: false, lastPageRead: 5, chapterNumber: 10),
            ],
          ),
        ],
      );

      final plan = await MihonBackupService.plan(backupBytes, fileName: 'test.tachibk');
      expect(plan.librarySeriesCount, 2);
      expect(plan.folderNames, ['Reading', 'Manhwa']);
      expect(plan.progressSeriesCount, 2);

      final res = await MihonBackupService.apply(plan);
      expect(res.seriesImported, 2);
      expect(res.foldersImported, 2);
      expect(MangaFolders.items.value.map((f) => f.name).toList(), ['Reading', 'Manhwa']);
      expect(MangaFavorites.items.value, hasLength(2));
      // Imported Mihon titles enter Library & Folders without being auto-favorited
      expect(MangaFavorites.favorites, isEmpty);

      final readingFolder = MangaFolders.byName('Reading')!;
      final manhwaFolder = MangaFolders.byName('Manhwa')!;
      expect(MangaFolders.seriesIn(readingFolder.id).map((m) => m.title).toSet(), {'Vinland Saga', 'Omniscient Reader'});
      expect(MangaFolders.seriesIn(manhwaFolder.id).map((m) => m.title).toList(), ['Omniscient Reader']);

      // Explicitly favoriting one series sets isFavorite without affecting folders, and unfavoriting keeps it in Library
      final vinlandInitial = MangaFavorites.findMatching(title: 'Vinland Saga')!;
      expect(MangaFavorites.isFavorite(vinlandInitial), isFalse);
      await MangaFavorites.toggle(vinlandInitial);
      expect(MangaFavorites.isFavorite(vinlandInitial), isTrue);
      expect(MangaFavorites.favorites.map((m) => m.title).toList(), ['Vinland Saga']);
      await MangaFavorites.toggle(vinlandInitial);
      expect(MangaFavorites.isFavorite(vinlandInitial), isFalse);
      expect(MangaFavorites.has(vinlandInitial), isTrue, reason: 'unfavoriting keeps series in its Library folders');
      // Re-favorite so we also verify re-import preserves explicit favorites
      await MangaFavorites.toggle(vinlandInitial);

      // Re-importing with further progress merges without creating duplicates
      final updatedBytes = MihonBackup.encode(
        categories: const [MihonBackupCategory(name: 'Reading', order: 0, id: 1)],
        manga: const [
          MihonBackupManga(
            source: 7,
            url: '/series/vinland-saga',
            title: 'vinland  saga!',
            categoryRefs: [1],
            chapters: [
              MihonBackupChapter(url: '/c/1', name: 'Chapter 1', read: true, chapterNumber: 1),
              MihonBackupChapter(url: '/c/2', name: 'Chapter 2', read: true, chapterNumber: 2),
              MihonBackupChapter(url: '/c/3', name: 'Chapter 3', read: true, chapterNumber: 3),
            ],
          ),
        ],
      );
      await MihonBackupService.apply(await MihonBackupService.plan(updatedBytes));
      expect(MangaFavorites.items.value, hasLength(2), reason: 'merged by normalised title without duplicating');
      expect(MangaFavorites.isFavorite(vinlandInitial), isTrue, reason: 're-import preserves explicit favorite mark');

      final vinland = MangaFavorites.findMatching(title: 'Vinland Saga')!;
      final vinlandProg = (await MangaHistory.forManga(vinland))!;
      expect(vinlandProg.readNumbers, [1.0, 2.0, 3.0]);

      // Caught-up series advances to Chapter 4 when source has Chapters 1..5
      final sourceOrder = [
        for (var i = 1; i <= 5; i++)
          MangaChapter(id: 'c$i', number: i.toDouble(), name: 'Chapter $i', url: '/c/$i', rawName: 'Chapter $i'),
      ];
      expect(vinlandProg.indexIn(sourceOrder), 3, reason: 'index 3 is Chapter 4 (next unread)');
      expect(vinlandProg.pageIn(sourceOrder), 0);
      expect(vinlandProg.isCaughtUpIn(sourceOrder), isFalse);
      expect([for (var i = 0; i < 5; i++) vinlandProg.isChapterRead(sourceOrder, i)], [true, true, true, false, false]);

      // Export back to .tachibk and decode
      final exported = await MihonBackupService.export();
      final roundTrip = MihonBackup.decode(exported);
      expect(roundTrip.categories.map((c) => c.name).toList(), ['Reading', 'Manhwa']);
      expect(roundTrip.libraryManga.map((m) => m.title).toSet(), {'Vinland Saga', 'Omniscient Reader'});
    });
  });

  group('Source auto-matching, switching, AccountSync, and Profiles', () {
    test('auto-matches imported series across sources, skips empty source, and keeps progress on source switch', () async {
      final imported = MihonBackupManga(
        source: 42,
        url: '/m/dungeon-meshi',
        title: 'Dungeon Meshi',
        chapters: const [
          MihonBackupChapter(url: '/c/1', name: 'Chapter 1', read: true, chapterNumber: 1),
          MihonBackupChapter(url: '/c/2', name: 'Chapter 2', read: false, lastPageRead: 9, chapterNumber: 2),
        ],
      );
      final plan = await MihonBackupService.plan(
        MihonBackup.encode(categories: const [MihonBackupCategory(name: 'Favorites', order: 0, id: 1)], manga: [imported]),
      );
      await MihonBackupService.apply(plan);
      final saved = MangaFavorites.items.value.single;
      expect(MangaSourceMatch.isImported(saved.id), isTrue);

      const deadCandidate = Manga(id: 'site:dead:1', title: 'Dungeon Meshi', url: 'https://dead.test/dm');
      const liveCandidate = Manga(id: '01LIVEWEEBCENTRALID0000001', title: 'Dungeon Meshi', url: '/series/01LIVEWEEBCENTRALID0000001');
      const altCandidate = Manga(id: 'site:mangadex.org:https://mangadex.org/title/dm', title: 'Dungeon Meshi', url: 'https://mangadex.org/title/dm');

      MangaSourceMatch.debugSearch = (_) async => const [
            MangaSourceCandidate(sourceKey: 'dead', sourceName: 'DeadSite', manga: deadCandidate, score: 1.02),
            MangaSourceCandidate(sourceKey: 'builtin', sourceName: 'WeebCentral', manga: liveCandidate, score: 1.0),
            MangaSourceCandidate(sourceKey: 'site/mangadex.org', sourceName: 'MangaDex', manga: altCandidate, score: 0.99),
          ];
      MangaSourceMatch.debugRawChapters = (src) async {
        if (src.id == deadCandidate.id) return const [];
        return [
          for (var i = 1; i <= 4; i++)
            MangaChapter(id: '${src.id}/c$i', number: i.toDouble(), rawName: 'Ch. $i', url: '/c/$i'),
        ];
      };

      final chaps = await chaptersOf(saved);
      expect(chaps, hasLength(4));
      expect(MangaFavorites.linkedOf(saved.id)?.id, liveCandidate.id, reason: 'skipped empty DeadSite and linked WeebCentral');
      expect(MangaSourceMatch.sourceLabelOf(saved), 'WeebCentral');

      // Switch manually to MangaDex: progress and folder membership stay intact, and reading syncs!
      await MangaSourceMatch.linkSource(saved, altCandidate);
      expect(MangaSourceMatch.sourceLabelOf(saved), 'MangaDex');
      final switchedOrder = readingOrder(await chaptersOf(saved));
      final beforeRead = (await MangaHistory.forManga(saved))!;
      expect(beforeRead.indexIn(switchedOrder), 1, reason: 'Chapter 2 in MangaDex');
      expect(beforeRead.pageIn(switchedOrder), 9);

      // Reading Chapter 3 triggers AccountSync for manga_read
      final pushedKinds = <String>[];
      AccountSync.debugSources([
        MangaFolders.syncSource,
        SyncSource(
          kind: 'manga_fav',
          snapshot: MangaFavorites.syncSnapshot,
          apply: MangaFavorites.syncApply,
          changes: MangaFavorites.revision,
          timeOf: (d) => (d['u'] as num?)?.toInt(),
        ),
        SyncSource(
          kind: 'manga_read',
          snapshot: MangaHistory.syncSnapshot,
          apply: MangaHistory.syncApply,
          changes: MangaHistory.revision,
          timeOf: (d) => (d['t'] as num?)?.toInt(),
          merge: MangaHistory.syncMerge,
        ),
      ]);
      AccountSync.debugSignIn('user_1', send: (kind, key, body) async {
        pushedKinds.add('$kind/$key');
      });

      await MangaHistory.save(saved, 2, 4, switchedOrder);
      await Future<void>.delayed(const Duration(milliseconds: 420));
      expect(pushedKinds, contains('manga_read/${saved.id}'));
      final afterRead = (await MangaHistory.forManga(saved))!;
      expect(afterRead.readNumbers, containsAll([1.0, 2.0]));
      expect(afterRead.page, 4);
    });

    test('isolates manga folders, library, and progress across Profiles', () async {
      final dir = await Directory.systemTemp.createTemp('vyse_manga_profiles');
      addTearDown(() async {
        Profiles.debugDir = null;
        await dir.delete(recursive: true);
      });
      Profiles.debugDir = dir;

      await Profiles.prepare();
      final f = await MangaFolders.create('Seinen');
      const berserk = Manga(id: 'm1', title: 'Berserk', url: '/s/m1');
      await MangaFavorites.setFolders(berserk, [f.id], folderNames: [f.name]);

      final second = (await Profiles.add('Sibling', copySettings: false, youName: 'Main'))!;
      final firstId = Profiles.list.value.first.id;

      await Profiles.swapTo(second.id);
      await MangaFavorites.reload();
      await MangaFolders.reload();
      MangaHistory.reload();

      expect(MangaFolders.items.value, isEmpty, reason: 'second profile starts with clean manga folders');
      expect(MangaFavorites.items.value, isEmpty);

      await Profiles.swapTo(firstId);
      await MangaFavorites.reload();
      await MangaFolders.reload();
      MangaHistory.reload();

      expect(MangaFolders.items.value.map((x) => x.name).toList(), ['Seinen']);
      expect(MangaFavorites.items.value.map((x) => x.title).toList(), ['Berserk']);
    });
  });

  group('MangaLibraryPage and Backup Dialog UI', () {
    setUpAll(() => Bed.boot(as: TargetPlatform.windows, warm: false));

    testWidgets('imports a .tachibk backup through the UI, switches folder tabs, and exports back to .tachibk', (t) async {
      final sampleBytes = MihonBackup.encode(
        categories: const [
          MihonBackupCategory(name: 'Reading', order: 0, id: 1),
          MihonBackupCategory(name: 'Manhwa', order: 1, id: 2),
        ],
        manga: const [
          MihonBackupManga(
            source: 1,
            url: '/m/berserk',
            title: 'Berserk',
            categoryRefs: [1],
            chapters: [
              MihonBackupChapter(url: '/c/12', name: 'Chapter 12', read: false, lastPageRead: 3, chapterNumber: 12),
            ],
          ),
          MihonBackupManga(
            source: 2,
            url: '/m/tower',
            title: 'Tower of God',
            categoryRefs: [2],
          ),
        ],
      );

      BackupFileIo.debugPick = () async => PickedBackupFile(name: 'mihon_sample.tachibk', bytes: sampleBytes);
      Uint8List? savedBytes;
      BackupFileIo.debugSave = (name, bytes) async {
        savedBytes = bytes;
        return name;
      };

      await t.pumpWidget(Bed.app(const Scaffold(body: MangaLibraryPage())));
      await Bed.settle(t, rounds: 3);

      expect(find.text('Your manga library is empty'), findsOneWidget);

      // Open Backup dialog -> Choose backup file -> Import Backup
      await t.tap(find.text('Backup'));
      await Bed.settle(t, rounds: 3);
      expect(find.text('Choose backup file…'), findsOneWidget);

      await t.tap(find.text('Choose backup file…'));
      await Bed.settle(t, rounds: 4);
      expect(find.text('mihon_sample.tachibk'), findsOneWidget);
      expect(find.text('Import Backup'), findsOneWidget);

      await t.tap(find.text('Import Backup'));
      await Bed.settle(t, rounds: 4);

      // Folder tabs and both series are now rendered
      expect(find.text('All · 2'), findsOneWidget);
      expect(find.text('Reading · 1'), findsOneWidget);
      expect(find.text('Manhwa · 1'), findsOneWidget);
      expect(find.text('Berserk'), findsOneWidget);
      expect(find.text('Tower of God'), findsOneWidget);

      // Filter to Manhwa tab
      await t.tap(find.text('Manhwa · 1'));
      await Bed.settle(t, rounds: 3);
      expect(find.text('Tower of God'), findsOneWidget);
      expect(find.text('Berserk'), findsNothing);

      // Export .tachibk from Backup dialog
      await t.tap(find.text('Backup'));
      await Bed.settle(t, rounds: 3);
      await t.tap(find.text('Export .tachibk backup'));
      await Bed.settle(t, rounds: 4);
      expect(savedBytes, isNotNull);
      expect(MihonBackup.decode(savedBytes!).manga, hasLength(2));
      await t.pump(const Duration(seconds: 4));
    });

    testWidgets('renders cleanly on narrow phone viewports (390x844) with bottom sheets', (t) async {
      t.view.physicalSize = const Size(390, 844);
      t.view.devicePixelRatio = 1.0;
      addTearDown(t.view.reset);

      await t.pumpWidget(Bed.app(const Scaffold(body: MangaLibraryPage())));
      await Bed.settle(t, rounds: 3);

      expect(find.text('Library'), findsOneWidget);
      expect(find.text('Backup'), findsOneWidget);
      expect(find.text('Folders'), findsOneWidget);

      // Opening Backup and Folders on phone presents modal bottom sheets without overflow
      await t.tap(find.text('Backup'));
      await Bed.settle(t, rounds: 3);
      expect(find.text('Mihon / Tachiyomi Backup'), findsOneWidget);
      await t.tap(find.text('Cancel'));
      await Bed.settle(t, rounds: 3);

      await t.tap(find.text('Folders'));
      await Bed.settle(t, rounds: 3);
      expect(find.text('Manage Folders'), findsOneWidget);
      await t.tap(find.text('Done'));
      await Bed.settle(t, rounds: 3);
    });
  });
}
