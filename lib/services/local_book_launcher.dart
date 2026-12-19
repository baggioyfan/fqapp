import 'package:material_ui/material_ui.dart';

import '../models/media_item.dart';
import '../pages/reader_page.dart';
import 'imported_book_store.dart';
import 'library_store.dart';
import 'reader_history.dart';

/// Opens a locally imported book from any entry (shelf, history, continue
/// reading, stats), even after the shelf entry has been removed (#778).
///
/// Returns false when the file backing the record is gone so callers can show
/// a message instead of leaving the tap dead.
Future<bool> openLocalBook(
  BuildContext context,
  MediaItem item, {
  ReaderStore? readerStore,
  ImportedBookStore? bookStore,
}) async {
  final store = bookStore ?? ImportedBookStore.instance;
  final book = await store.book(item.id);
  if (!context.mounted) return false;
  if (book == null || book.chapters.isEmpty) return false;
  final resolvedStore = readerStore ?? LibraryStore.instance;
  Map<String, dynamic>? saved;
  try {
    saved = await ReaderHistory(resolvedStore).load(book.id);
  } catch (_) {}
  if (!context.mounted) return false;
  var startIndex = book.chapters.indexWhere(
    (chapter) => chapter.itemId == saved?['chapterId']?.toString(),
  );
  if (startIndex < 0) {
    final episode = num.tryParse(saved?['episode']?.toString() ?? '');
    startIndex = episode != null && episode.isFinite
        ? episode.toInt().clamp(0, book.chapters.length - 1).toInt()
        : 0;
  }
  await Navigator.push<void>(
    context,
    MaterialPageRoute<void>(
      builder: (_) => ReaderPage(
        bookId: book.id,
        title: item.title.trim().isNotEmpty ? item.title : book.title,
        chapters: book.chapters,
        startIndex: startIndex,
        localOnly: true,
        readerStore: resolvedStore,
        chapterLoader: (chapter) => store.chapterText(book.id, chapter.itemId),
      ),
    ),
  );
  return true;
}
