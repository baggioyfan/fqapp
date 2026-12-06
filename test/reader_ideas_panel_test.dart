import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/models/book_comment.dart';
import 'package:fqapp/models/chapter_ideas.dart';
import 'package:fqapp/services/reader_preferences.dart';
import 'package:fqapp/widgets/reader/reader_ideas_panel.dart';
import 'package:fqapp/widgets/reader/reader_ideas_sheet.dart';

ChapterIdeas _ideas({int count = 12}) => ChapterIdeas(
  paragraphs: [
    ParagraphIdeas(
      paraIndex: 0,
      count: count,
      userCount: count,
      isAuthor: false,
    ),
  ],
);

Future<void> _pumpSheet(
  WidgetTester tester, {
  String? Function(int paraIndex)? quoteOf,
  Future<BookCommentPage> Function(ParagraphIdeas, String?)? load,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: ReaderIdeasSheet(
          ideas: _ideas(),
          preset: ReaderThemePreset.light,
          quoteOf: quoteOf,
          loadComments:
              load ??
              (_, _) async => const BookCommentPage(
                comments: [BookComment(id: 'a1', text: '第一段的段评')],
              ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

/// Height of the box the panel hands its body.
///
/// Measured on the body rather than on [ReaderIdeasPanel] itself, whose element
/// is the `LayoutBuilder` and therefore fills whatever the parent offers.
double _panelHeight(WidgetTester tester) =>
    tester.getSize(find.byKey(const Key('panel-body'))).height;

void main() {
  group('段评面板的原文引用', () {
    testWidgets('prints the paragraph the comments belong to', (tester) async {
      await _pumpSheet(tester, quoteOf: (paraIndex) => '第 $paraIndex 段的原文');

      expect(find.byKey(const Key('reader-ideas-quote')), findsOneWidget);
      expect(find.text('第 0 段的原文'), findsOneWidget);
    });

    testWidgets('hides the block when the caller cannot resolve the text', (
      tester,
    ) async {
      // Plain-text sources carry no paragraph ids, so the reader cannot line
      // the block up with the comment's para_index and must not guess.
      await _pumpSheet(tester, quoteOf: (_) => null);

      expect(find.byKey(const Key('reader-ideas-quote')), findsNothing);
    });
  });

  group('段评面板高度', () {
    Future<void> pumpPanel(WidgetTester tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: ReaderIdeasPanel(
                handleColor: const Color(0xFF999999),
                child: const SizedBox.expand(key: Key('panel-body')),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('rests at init_view_height_percent and grows on drag', (
      tester,
    ) async {
      await pumpPanel(tester);
      expect(_panelHeight(tester), moreOrLessEquals(392, epsilon: 0.01));

      await tester.drag(
        find.byKey(const Key('reader-ideas-grabber')),
        const Offset(0, -200),
      );
      await tester.pumpAndSettle();
      // enable_expand tops out at maxFactor, never at the full viewport.
      expect(_panelHeight(tester), moreOrLessEquals(542, epsilon: 0.01));

      await tester.drag(
        find.byKey(const Key('reader-ideas-grabber')),
        const Offset(0, 200),
      );
      await tester.pumpAndSettle();
      expect(_panelHeight(tester), moreOrLessEquals(392, epsilon: 0.01));
    });
  });
}
