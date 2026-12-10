import 'package:flutter_test/flutter_test.dart';
import 'package:playback_core/playback_core.dart';

void main() {
  test('setQueue assigns distinct monotonic playlistItemIds even for duplicate items', () {
    final queue = QueueService();
    addTearDown(queue.dispose);

    const ep1 = {'Id': 'ep-1', 'Name': 'Episode 1'};
    const ep2 = {'Id': 'ep-2', 'Name': 'Episode 2'};
    queue.setQueue([ep1, ep2, ep1], startIndex: 0);

    expect(queue.entryIds, hasLength(3));
    expect(queue.entryIds.toSet(), hasLength(3));
    final firstSetIds = List<String>.of(queue.entryIds);
    expect(queue.currentPlaylistItemId, firstSetIds[0]);
    expect(queue.indexOfPlaylistItemId(firstSetIds[2]), 2);

    queue.setQueue([ep1, ep2], startIndex: 1);
    expect(queue.entryIds.toSet().intersection(firstSetIds.toSet()), isEmpty);
    expect(queue.currentPlaylistItemId, queue.entryIds[1]);
  });

  test('insertNext keeps entryIds aligned both unshuffled and shuffled', () {
    final queue = QueueService();
    addTearDown(queue.dispose);

    const a = {'Id': 'a'};
    const b = {'Id': 'b'};
    const c = {'Id': 'c'};
    const inserted = {'Id': 'next'};

    queue.setQueue([a, b, c], startIndex: 1);
    final bId = queue.currentPlaylistItemId!;
    queue.insertNext(inserted);

    expect(queue.items, [a, b, inserted, c]);
    expect(queue.currentIndex, 1);
    expect(queue.currentPlaylistItemId, bId);
    final insertedId = queue.playlistItemIdAt(2)!;
    expect(queue.entryIds, hasLength(4));
    expect(queue.entryIds.toSet(), hasLength(4));

    queue.toggleShuffle();
    expect(queue.isShuffled, isTrue);
    expect(queue.currentIndex, 0);
    expect(queue.currentPlaylistItemId, bId);

    const insertedShuffled = {'Id': 'next-shuffled'};
    queue.insertNext(insertedShuffled);
    expect(queue.items[1], insertedShuffled);
    final shuffledInsertedId = queue.playlistItemIdAt(1)!;

    queue.toggleShuffle();
    expect(queue.isShuffled, isFalse);
    final restoredBIdx = queue.indexOfPlaylistItemId(bId);
    expect(queue.currentIndex, restoredBIdx);
    expect(queue.items[restoredBIdx + 1], insertedShuffled);
    expect(queue.playlistItemIdAt(restoredBIdx + 1), shuffledInsertedId);
    expect(queue.indexOfPlaylistItemId(insertedId), greaterThan(restoredBIdx));
  });

  test('moveItem and reorder preserve currentPlaylistItemId across duplicate items', () {
    final queue = QueueService();
    addTearDown(queue.dispose);

    const ep1 = {'Id': 'ep-1'};
    const ep2 = {'Id': 'ep-2'};
    queue.setQueue([ep1, ep2, ep1], startIndex: 2);
    final thirdId = queue.currentPlaylistItemId!;

    queue.moveItem(2, 0);
    expect(queue.items, [ep1, ep1, ep2]);
    expect(queue.currentIndex, 0);
    expect(queue.currentPlaylistItemId, thirdId);

    queue.reorder(0, 3);
    expect(queue.items, [ep1, ep2, ep1]);
    expect(queue.currentIndex, 2);
    expect(queue.currentPlaylistItemId, thirdId);
  });

  test('removeAt removes matching entryId in originalOrder and updates currentIndex', () {
    final queue = QueueService();
    addTearDown(queue.dispose);

    const a = {'Id': 'dup'};
    const b = {'Id': 'mid'};
    queue.setQueue([a, b, a], startIndex: 2);
    final firstId = queue.playlistItemIdAt(0)!;
    final thirdId = queue.playlistItemIdAt(2)!;

    queue.removeAt(0);
    expect(queue.items, [b, a]);
    expect(queue.currentIndex, 1);
    expect(queue.currentPlaylistItemId, thirdId);
    expect(queue.indexOfPlaylistItemId(firstId), -1);

    queue.toggleShuffle();
    queue.toggleShuffle();
    expect(queue.items, [b, a]);
    expect(queue.entryIds, hasLength(2));
    expect(queue.currentPlaylistItemId, thirdId);
  });
}
