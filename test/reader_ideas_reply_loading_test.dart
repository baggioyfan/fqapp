import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/book_comment.dart';
import 'package:fqapp/models/chapter_ideas.dart';
import 'package:fqapp/models/comment_reply.dart';
import 'package:fqapp/services/app_log.dart';
import 'package:fqapp/services/reader_preferences.dart';
import 'package:fqapp/widgets/reader/reader_ideas_sheet.dart';

ChapterIdeas _ideas() => ChapterIdeas.fromPayload(const {
  'code': 0,
  'data': {
    'data': {
      '0': {
        'count': 1,
        'infos': [
          {'comment_id': 'a1'},
        ],
      },
    },
  },
});

void main() {
  setUp(() {
    AppLog.instance.clear();
    SharedPreferences.setMockInitialValues({'reader_page_mode': 'paged'});
    TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(
      AppLifecycleState.resumed,
    );
  });

  Future<void> pumpSheet(
    WidgetTester tester, {
    required Future<BookCommentPage> Function(ParagraphIdeas, String?) load,
    required Future<CommentReplyPage> Function(BookComment) replyLoader,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ReaderIdeasSheet(
            ideas: _ideas(),
            preset: ReaderThemePreset.light,
            loadComments: load,
            replyLoader: replyLoader,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  BookCommentPage oneComment({int replyCount = 0}) => BookCommentPage(
    comments: [
      BookComment(
        id: 'a1',
        text: '主评论内容',
        userName: '评论用户',
        replyCount: replyCount,
      ),
    ],
  );

  testWidgets('挂载评论行不请求回复，也不渲染预览盒', (tester) async {
    var loads = 0;
    await pumpSheet(
      tester,
      load: (_, _) async => oneComment(replyCount: 2),
      replyLoader: (_) async {
        loads++;
        return const CommentReplyPage(
          replies: [CommentReply(id: 'r1', text: '未请求的回复')],
          totalCount: 1,
        );
      },
    );

    expect(loads, 0);
    expect(find.text('展开 2 条回复'), findsOneWidget);
    expect(find.byKey(const ValueKey('reader_reply_list_a1')), findsNothing);
    expect(find.textContaining('未请求的回复', findRichText: true), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('点击展开才加载全部回复，收起与重新展开不重复请求', (tester) async {
    var loads = 0;
    await pumpSheet(
      tester,
      load: (_, _) async => oneComment(replyCount: 2),
      replyLoader: (_) async {
        loads++;
        return const CommentReplyPage(
          replies: [
            CommentReply(id: 'r1', text: '第一条回复'),
            CommentReply(id: 'r2', text: '第二条回复'),
            CommentReply(id: 'r3', text: '第三条回复'),
          ],
          totalCount: 3,
        );
      },
    );

    await tester.tap(find.text('展开 2 条回复'));
    await tester.pumpAndSettle();
    expect(loads, 1);
    expect(find.textContaining('第一条回复', findRichText: true), findsOneWidget);
    expect(find.textContaining('第三条回复', findRichText: true), findsOneWidget);
    expect(find.text('收起'), findsOneWidget);
    expect(
      AppLog.instance.entries.map((entry) => entry.message),
      contains(contains('event=result comment=a1 mode=manual mounted=true')),
    );

    await tester.tap(find.text('收起'));
    await tester.pumpAndSettle();
    expect(loads, 1);
    expect(find.byKey(const ValueKey('reader_reply_list_a1')), findsNothing);
    expect(find.text('展开 2 条回复'), findsOneWidget);

    await tester.tap(find.text('展开 2 条回复'));
    await tester.pumpAndSettle();
    expect(loads, 1);
    expect(find.textContaining('第三条回复', findRichText: true), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('手动加载失败可重试', (tester) async {
    var loads = 0;
    await pumpSheet(
      tester,
      load: (_, _) async => oneComment(replyCount: 1),
      replyLoader: (_) async {
        loads++;
        if (loads == 1) throw StateError('请求失败');
        return const CommentReplyPage(
          replies: [CommentReply(id: 'r1', text: '重试后返回的回复')],
          totalCount: 1,
        );
      },
    );

    await tester.tap(find.text('展开 1 条回复'));
    await tester.pumpAndSettle();
    expect(loads, 1);
    expect(find.text('回复加载失败，点击重试'), findsOneWidget);
    expect(
      AppLog.instance.entries.map((entry) => entry.message),
      contains(contains('event=error comment=a1 mode=manual')),
    );

    await tester.tap(find.text('回复加载失败，点击重试'));
    await tester.pumpAndSettle();
    expect(loads, 2);
    expect(find.textContaining('重试后返回的回复', findRichText: true), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('服务端回复计数为零时不显示入口也不请求回复（issue #173）', (tester) async {
    var loads = 0;
    await pumpSheet(
      tester,
      load: (_, _) async => oneComment(),
      replyLoader: (_) async {
        loads++;
        return const CommentReplyPage(
          replies: [CommentReply(id: 'r1', text: '计数为零的回复')],
          totalCount: 1,
        );
      },
    );

    expect(find.text('展开 0 条回复'), findsNothing);
    expect(find.text('回复'), findsNothing);
    expect(find.byKey(const ValueKey('reader_reply_toggle_a1')), findsNothing);
    expect(loads, 0);
  });

  group('回复计数解析', () {
    test('stat 里没有时回落到评论自身的 reply_count', () {
      final page = parseParagraphComments({
        'code': 0,
        'data': {
          'data_list': [
            {
              'comment': {
                'comment_id': 'a1',
                'reply_count': 3,
                'common': {
                  'content': {'text': '换了个位置放计数'},
                  'user_info': {
                    'base_info': {'user_name': '甲'},
                  },
                },
                'stat': {'digg_count': 3},
              },
            },
          ],
        },
      });
      expect(page.comments.single.replyCount, 3);
    });

    test('同一个键仍然是首选', () {
      final page = parseParagraphComments({
        'code': 0,
        'data': {
          'data_list': [
            {
              'comment': {
                'comment_id': 'a1',
                'reply_count': 9,
                'common': {
                  'content': {'text': '正文'},
                },
                'stat': {'reply_count': 2},
              },
            },
          ],
        },
      });
      expect(page.comments.single.replyCount, 2);
    });
  });
}
