import 'dart:async';
import 'dart:math';

enum RepeatMode { none, repeatOne, repeatAll }

class QueueService {
  final List<dynamic> _items = [];
  final List<String> _entryIds = [];
  final List<dynamic> _originalOrder = [];
  final List<String> _originalEntryIds = [];
  int _nextEntryId = 0;
  int _currentIndex = -1;
  RepeatMode _repeatMode = RepeatMode.none;
  bool _shuffled = false;

  final _queueChangedController = StreamController<void>.broadcast();

  Stream<void> get queueChangedStream => _queueChangedController.stream;

  List<dynamic> get items => List.unmodifiable(_items);
  List<String> get entryIds => List.unmodifiable(_entryIds);

  dynamic get currentItem =>
      (_currentIndex >= 0 && _currentIndex < _items.length)
          ? _items[_currentIndex]
          : null;

  String? get currentPlaylistItemId =>
      (_currentIndex >= 0 && _currentIndex < _entryIds.length)
          ? _entryIds[_currentIndex]
          : null;

  String? playlistItemIdAt(int index) =>
      (index >= 0 && index < _entryIds.length) ? _entryIds[index] : null;

  int indexOfPlaylistItemId(String playlistItemId) =>
      _entryIds.indexOf(playlistItemId);

  String _allocateEntryId() => 'playlistItem${_nextEntryId++}';

  int get currentIndex => _currentIndex;
  int get length => _items.length;
  RepeatMode get repeatMode => _repeatMode;
  bool get isShuffled => _shuffled;

  bool get hasNext {
    if (_repeatMode == RepeatMode.repeatAll) return _items.isNotEmpty;
    return _currentIndex < _items.length - 1;
  }

  bool get hasPrevious {
    if (_repeatMode == RepeatMode.repeatAll) return _items.isNotEmpty;
    return _currentIndex > 0;
  }

  dynamic get peekNext {
    if (_currentIndex < _items.length - 1) return _items[_currentIndex + 1];
    if (_repeatMode == RepeatMode.repeatAll && _items.isNotEmpty) return _items[0];
    return null;
  }

  void setQueue(List<dynamic> items, {int startIndex = 0}) {
    final ids = [for (var i = 0; i < items.length; i++) _allocateEntryId()];
    _items
      ..clear()
      ..addAll(items);
    _entryIds
      ..clear()
      ..addAll(ids);
    _originalOrder
      ..clear()
      ..addAll(items);
    _originalEntryIds
      ..clear()
      ..addAll(ids);
    _shuffled = false;
    _currentIndex = items.isEmpty ? -1 : startIndex.clamp(0, _items.length - 1);
    _queueChangedController.add(null);
  }

  void addItems(List<dynamic> items) {
    final ids = [for (var i = 0; i < items.length; i++) _allocateEntryId()];
    _items.addAll(items);
    _entryIds.addAll(ids);
    _originalOrder.addAll(items);
    _originalEntryIds.addAll(ids);
    _queueChangedController.add(null);
  }

  void insertNext(dynamic item) {
    final id = _allocateEntryId();
    final insertAt = (_currentIndex + 1).clamp(0, _items.length);
    _items.insert(insertAt, item);
    _entryIds.insert(insertAt, id);
    if (!_shuffled) {
      final origAt = insertAt.clamp(0, _originalOrder.length);
      _originalOrder.insert(origAt, item);
      _originalEntryIds.insert(origAt, id);
    } else {
      final currentId = currentPlaylistItemId;
      final origIdx =
          currentId != null ? _originalEntryIds.indexOf(currentId) : -1;
      if (origIdx >= 0) {
        _originalOrder.insert(origIdx + 1, item);
        _originalEntryIds.insert(origIdx + 1, id);
      } else {
        _originalOrder.add(item);
        _originalEntryIds.add(id);
      }
    }
    _queueChangedController.add(null);
  }

  void addToQueue(dynamic item) {
    final id = _allocateEntryId();
    _items.add(item);
    _entryIds.add(id);
    _originalOrder.add(item);
    _originalEntryIds.add(id);
    _queueChangedController.add(null);
  }

  bool next() {
    if (_items.isEmpty) return false;
    if (_repeatMode == RepeatMode.repeatOne) return true;
    if (_currentIndex < _items.length - 1) {
      _currentIndex++;
      _queueChangedController.add(null);
      return true;
    }
    if (_repeatMode == RepeatMode.repeatAll) {
      _currentIndex = 0;
      _queueChangedController.add(null);
      return true;
    }
    return false;
  }

  bool previous() {
    if (_items.isEmpty) return false;
    if (_currentIndex > 0) {
      _currentIndex--;
      _queueChangedController.add(null);
      return true;
    }
    if (_repeatMode == RepeatMode.repeatAll) {
      _currentIndex = _items.length - 1;
      _queueChangedController.add(null);
      return true;
    }
    return false;
  }

  void jumpTo(int index) {
    if (index >= 0 && index < _items.length) {
      _currentIndex = index;
      _queueChangedController.add(null);
    }
  }

  /// Moves the item at [fromIndex] to the final 0-based [toIndex], keeping
  /// [currentIndex] pointing at the same queue entry.
  void moveItem(int fromIndex, int toIndex) {
    if (_items.isEmpty) return;
    final from = fromIndex.clamp(0, _items.length - 1);
    final to = toIndex.clamp(0, _items.length - 1);
    if (from == to) return;

    final currentId = currentPlaylistItemId;
    final movedItem = _items.removeAt(from);
    final movedId = _entryIds.removeAt(from);
    _items.insert(to, movedItem);
    _entryIds.insert(to, movedId);

    if (!_shuffled &&
        from < _originalOrder.length &&
        from < _originalEntryIds.length) {
      final origItem = _originalOrder.removeAt(from);
      final origId = _originalEntryIds.removeAt(from);
      _originalOrder.insert(to.clamp(0, _originalOrder.length), origItem);
      _originalEntryIds.insert(to.clamp(0, _originalEntryIds.length), origId);
    }

    if (currentId != null) {
      final idx = _entryIds.indexOf(currentId);
      if (idx >= 0) _currentIndex = idx;
    }
    _queueChangedController.add(null);
  }

  /// Moves the item at [oldIndex] to [newIndex], keeping [currentIndex]
  /// pointing at the same item. Indices are clamped to the queue bounds.
  void reorder(int oldIndex, int newIndex) {
    if (_items.isEmpty) return;
    final from = oldIndex.clamp(0, _items.length - 1);
    var to = newIndex.clamp(0, _items.length);
    if (to > from) to -= 1;
    moveItem(from, to);
  }

  void removeAt(int index) {
    if (index < 0 || index >= _items.length) return;
    _items.removeAt(index);
    final removedId = _entryIds.removeAt(index);
    final origIdx = _originalEntryIds.indexOf(removedId);
    if (origIdx >= 0) {
      _originalEntryIds.removeAt(origIdx);
      if (origIdx < _originalOrder.length) {
        _originalOrder.removeAt(origIdx);
      }
    }
    if (_items.isEmpty) {
      _currentIndex = -1;
    } else if (index < _currentIndex) {
      _currentIndex--;
    } else if (index == _currentIndex) {
      _currentIndex = _currentIndex.clamp(0, _items.length - 1);
    }
    _queueChangedController.add(null);
  }

  void toggleRepeat() {
    switch (_repeatMode) {
      case RepeatMode.none:
        _repeatMode = RepeatMode.repeatAll;
      case RepeatMode.repeatAll:
        _repeatMode = RepeatMode.repeatOne;
      case RepeatMode.repeatOne:
        _repeatMode = RepeatMode.none;
    }
    _queueChangedController.add(null);
  }

  void toggleShuffle() {
    if (_shuffled) {
      _unshuffle();
    } else {
      _shuffle();
    }
    _queueChangedController.add(null);
  }

  void _shuffle() {
    if (_items.length <= 1) return;
    final hasCurrent = _currentIndex >= 0 && _currentIndex < _items.length;
    final current = hasCurrent ? _items[_currentIndex] : null;
    final currentId = hasCurrent ? _entryIds[_currentIndex] : null;
    final rest = [
      for (var i = 0; i < _items.length; i++)
        if (!hasCurrent || i != _currentIndex) (item: _items[i], id: _entryIds[i]),
    ];
    rest.shuffle(Random());
    _items.clear();
    _entryIds.clear();
    if (hasCurrent && currentId != null) {
      _items.add(current);
      _entryIds.add(currentId);
      _currentIndex = 0;
    } else {
      _currentIndex = -1;
    }
    for (final entry in rest) {
      _items.add(entry.item);
      _entryIds.add(entry.id);
    }
    _shuffled = true;
  }

  void _unshuffle() {
    final currentId = currentPlaylistItemId;
    _items
      ..clear()
      ..addAll(_originalOrder);
    _entryIds
      ..clear()
      ..addAll(_originalEntryIds);
    if (_items.isEmpty) {
      _currentIndex = -1;
    } else if (currentId != null) {
      final idx = _entryIds.indexOf(currentId);
      _currentIndex = idx >= 0 ? idx : 0;
    } else {
      _currentIndex = 0;
    }
    _shuffled = false;
  }

  void clear() {
    _items.clear();
    _entryIds.clear();
    _originalOrder.clear();
    _originalEntryIds.clear();
    _currentIndex = -1;
    _shuffled = false;
    _repeatMode = RepeatMode.none;
    _queueChangedController.add(null);
  }

  void dispose() {
    _queueChangedController.close();
  }
}
