import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:vyse_tv/data/manga/aidoku/aidoku_models.dart';
import 'package:vyse_tv/data/manga/aidoku/aidoku_sources.dart';
import 'package:vyse_tv/data/manga/aidoku/postcard.dart';
import 'package:vyse_tv/data/manga/aidoku/wasm_vm.dart';

/// Builds a minimal valid WASM module exporting `add(i32, i32) -> i32`
/// and `call_host(i32) -> i32` which invokes imported `env.double_async(i32) -> i32`.
Uint8List _buildTestWasm() {
  final b = BytesBuilder();
  // Magic + version 1
  b.add(const [0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00]);

  void section(int id, List<int> payload) {
    b.addByte(id);
    b.addByte(payload.length);
    b.add(payload);
  }

  // Type section (1):
  // type 0: (i32) -> (i32)
  // type 1: (i32, i32) -> (i32)
  section(1, [
    0x02,
    0x60, 0x01, 0x7F, 0x01, 0x7F,
    0x60, 0x02, 0x7F, 0x7F, 0x01, 0x7F,
  ]);

  // Import section (2): env.double_async (func, type 0)
  final mod = utf8.encode('env');
  final name = utf8.encode('double_async');
  section(2, [
    0x01,
    mod.length, ...mod,
    name.length, ...name,
    0x00, 0x00,
  ]);

  // Function section (3): func 1 -> type 1 (add), func 2 -> type 0 (call_host)
  section(3, [0x02, 0x01, 0x00]);

  // Export section (7): "add" -> func 1, "call_host" -> func 2
  final addName = utf8.encode('add');
  final hostName = utf8.encode('call_host');
  section(7, [
    0x02,
    addName.length, ...addName, 0x00, 0x01,
    hostName.length, ...hostName, 0x00, 0x02,
  ]);

  // Code section (10):
  // body 0 (add): local.get 0, local.get 1, i32.add, end
  const bodyAdd = [0x00, 0x20, 0x00, 0x20, 0x01, 0x6A, 0x0B];
  // body 1 (call_host): local.get 0, call 0, i32.const 1, i32.add, end
  const bodyHost = [0x00, 0x20, 0x00, 0x10, 0x00, 0x41, 0x01, 0x6A, 0x0B];
  section(10, [
    0x02,
    bodyAdd.length, ...bodyAdd,
    bodyHost.length, ...bodyHost,
  ]);

  return b.toBytes();
}

void main() {
  group('WasmVM', () {
    test('executes sync functions and async host imports', () async {
      final mod = WasmModule.parse(_buildTestWasm());
      final inst = await mod.instantiate({
        'env': {
          'double_async': (instance, args) async {
            await Future<void>.delayed(const Duration(milliseconds: 1));
            return [((args[0] as int) * 2).toSigned(32)];
          },
        },
      });

      final sum = await inst.call('add', [19, 23]);
      expect(sum, [42]);

      final res = await inst.call('call_host', [20]);
      expect(res, [41]);
    });
  });

  group('Postcard codec & Aidoku models', () {
    test('round-trips Manga and Chapters', () {
      const manga = AidokuManga(
        key: 'solo-leveling',
        title: 'Solo Leveling',
        cover: 'https://example.com/cover.jpg',
        authors: ['Chugong'],
        description: 'Arise.',
        tags: ['Action', 'Fantasy'],
        status: 2,
        contentRating: 1,
        viewer: 4,
        chapters: [
          AidokuChapter(
            key: 'ch-1',
            title: 'Prologue',
            chapterNumber: 1.0,
            volumeNumber: 1.0,
            dateUploaded: 1700000000,
            scanlators: ['Flame'],
            url: 'https://example.com/ch-1',
            locked: false,
          ),
        ],
      );

      final w = PostcardWriter();
      manga.encode(w);
      final decoded = AidokuManga.decode(PostcardReader(w.toBytes()));

      expect(decoded.key, manga.key);
      expect(decoded.title, manga.title);
      expect(decoded.cover, manga.cover);
      expect(decoded.authors, manga.authors);
      expect(decoded.tags, manga.tags);
      expect(decoded.status, 2);
      expect(decoded.statusLabel(), 'Completed');
      expect(decoded.chapters?.length, 1);
      expect(decoded.chapters!.first.displayName(), 'Vol. 1 Ch. 1 - Prologue');
      expect(decoded.chapters!.first.dateUploaded, 1700000000);
    });

    test('resolves repo entry URLs and normalizes repo roots', () {
      expect(
        AidokuSources.normalizeRepoUrl('https://aidoku-community.github.io/sources'),
        'https://aidoku-community.github.io/sources/index.min.json',
      );
      final entry = AidokuRepoEntry.fromJson(
        const {
          'id': 'en.atsumaru',
          'name': 'Atsumaru',
          'version': 3,
          'iconURL': 'icons/en.atsumaru.png',
          'downloadURL': 'sources/en.atsumaru-v3.aix',
          'languages': ['en'],
          'contentRating': 1,
        },
        repoUrl: 'https://aidoku-community.github.io/sources/index.min.json',
      );
      expect(
        entry.iconUrl,
        'https://aidoku-community.github.io/sources/icons/en.atsumaru.png',
      );
      expect(
        entry.downloadUrl,
        'https://aidoku-community.github.io/sources/sources/en.atsumaru-v3.aix',
      );
      expect(entry.isNsfw, isFalse);
    });
  });
}
