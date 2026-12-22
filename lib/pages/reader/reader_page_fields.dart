part of '../reader_page.dart';

/// State storage for [ReaderPage]: chapter text, paging layout, selection,
/// listening and device state.
mixin _ReaderPageFields on State<ReaderPage> {
  final _joinedKey = GlobalKey<ReaderJoinedScrollState>();
  late int _index;
  final ScrollController _scrollController = ScrollController();
  Timer? _saveTimer;
  // 小米公平运行内存 KILL 广播的刷盘注销函数：dispose 时注销，避免 KILL
  // 到达时调用已 dispose 页面的保存。
  VoidCallback? _unregisterFairMemoryFlush;

  /// 滚动模式下拖过边界的累计量：超过阈值才触发连续阅读跨章，避免轻微
  /// 回弹误触（与分页视图的 32px 边界阈值一致）。带符号：拖过底部为正，
  /// 拖过顶部为负；同一拖拽内反向会抵消累计量。
  double _scrollOverscroll = 0;

  /// In-flight chapter fetches keyed by chapter id: prefetching a neighbour or
  /// refreshing a cached chapter must not cancel the chapter being read.
  final ChapterRequestTracker _chapterRequestHandles = ChapterRequestTracker();

  String _content = '';
  ChapterContent _chapterContent = ChapterContent(blocks: const []);
  TextReplacementResult? _replacement;
  TextReplacementCancellation? _replacementCancellation;
  int _replacementGeneration = 0;

  ChapterIdeas _ideas = ChapterIdeas.empty;
  /// 最近几章段评数据的快照，用来判断重进章节时是否真的变了（只有版本与
  /// 全部段评内容都一致才跳过刷新）。
  final _ideasCache = <String, ({String version, ChapterIdeas ideas})>{};

  /// Per-book comment switch cached from `comment/user_config/get`: one call
  /// per book, and a failed call must keep the entry points visible.
  String? _commentConfigBookId;
  bool _commentConfigShow = true;
  bool _loading = true;
  bool _progressReady = false;
  double _lastPosition = 0;
  double _lastMaxScroll = 0;
  String? _error;
  ReaderPreferences _preferences = const ReaderPreferences();
  ReaderThemePreset _dayTheme = ReaderThemePreset.light;
  final ValueNotifier<bool> _controlsVisibility = ValueNotifier(false);
  bool get _controlsVisible => _controlsVisibility.value;
  late final AnimationController _chrome;
  bool _reduceReaderMotion = false;
  bool _settingsPreviewActive = false;
  int? _settingsPreviewSourceOffset;
  int _settingsPreviewRevision = 0;
  int _readerNavigationGeneration = 0;
  Future<void>? _bookmarkNavigationTask;
  bool _progressPreviewActive = false;
  bool _readerPanelOpen = false;

  /// 桌面沉浸式阅读往外壳（[DesktopShellState]）登记窗口栏状态时用的身份。
  ///
  /// 一个页面实例一个 owner：窗口栏按它在栈里的位置决定显示「返回 / 侧栏 /
  /// 全屏」，退出阅读页时用同一个 owner 注销，不会误清掉别的页面的登记。
  final Object _desktopShellOwner = Object();
  bool _desktopCanToggleSidebar = false;
  bool _desktopCanToggleFullscreen = false;
  double? _pendingChapterPreview;
  bool _chapterPreviewScheduled = false;
  int? _previewLoadGeneration;
  double? _chapterPreviewFraction;
  ReaderTextSelection? _locationHighlight;
  Timer? _locationHighlightTimer;
  ReaderVideoMatch? _videoMatch;
  BackendRequest? _videoMatchRequest;
  BackendRequest? _videoOpenRequest;
  bool get _openingVideo => _videoOpenRequest != null;
  DateTime? _videoMatchAttempt;
  AudioToneSet? _readerTones;
  BackendRequest? _readerTonesRequest;
  DateTime? _readerTonesAttempt;

  /// 自动翻页: a repeating timer flips forward every [ReaderPreferences.autoTurnSeconds]
  /// seconds; any tap or drag stops it. See
  /// .agents/notes/implemented/feature/2026-09-11-reader-paragraph-bubble.md
  Timer? _autoTurnTimer;

  /// 听书跟随翻页: the audio page is narrating this chapter, so land on the
  /// page holding the estimated playback position. Instant jumps — the
  /// narration keeps moving and an animated chase would always lag.
  ///
  /// 用户接管闩锁：手动翻页后短时间内不跟随。
  ///
  /// 官方对普通翻页的处理见 `AudioSyncReaderController.java:1242-1295`
  /// （`handlePlayWhenPageChange`）：置 `C=true`、暂停播放并亮出「原进度 /
  /// 从本页听」。跟随并不会自己恢复，直到用户点「原进度」（`K()`，:768）。
  /// 这里同样在 [_pauseListenFollow] 里直接关掉跟随；闩锁只是兜住「又在
  /// 15 秒内被重新打开」的路径，恢复播放时由 [_onListeningTick] 清掉。
  DateTime _listenFollowPausedUntil = DateTime.fromMillisecondsSinceEpoch(0);

  /// 朗读句高亮：与跟随翻页独立同步，跟随关闭时高亮仍可显示；切章、关闭
  /// 或未在读本章时清空。暂停保留（官方暂停时朗读标记仍在正文上）。
  (int, int)? _narrationRange;

  /// 双击跳读是否可用：正在听这本书就行，本章或别的章都可以（跨章跳）。
  ///
  /// 单独存一份是因为它得跟着会话变，而高亮没变化时不会触发重建。
  bool _doubleTapArmed = false;

  /// 上一拍这本书是否在播。用来识别「暂停后继续播放」：官方
  /// `AudioSyncReaderController.java:381` `onPlayResume` 会立刻恢复跟随，
  /// 不受手动翻页那 15 秒闩锁影响。
  bool _listenWasPlaying = false;

  /// 「正文字符位置 ↔ 音频时间」对照表，句高亮 / 跟随翻页 / 双击跳读共用。
  ///
  /// 排版（换字号、换分页方式）或字幕轨换了才重建；两者都用 identical 判断，
  /// 日常 tick 不会重建。
  CueIndex _cueIndex = CueIndex.empty;
  Object? _cueIndexLayout;
  SubtitleTrack? _cueIndexTrack;

  /// 非当前播放章的字幕轨，键 = 章节 id。
  ///
  /// 会话里只存在正在播那一章的轨。停在别的章时双击跳读要先有本章字幕，
  /// 所以按章补取一次留着，翻回来不用再请求。
  final _cueTracks = <String, SubtitleTrack>{};

  /// 正在补取的字幕请求，键 = 章节 id。双击连点时不重复发请求。
  final _cueTrackRequests = <String, Future<SubtitleTrack>>{};

  int _loadGeneration = 0;
  // Legado-style reading time: deltas are settled at scroll stops, chapter
  // switches and dispose, so no background timer is needed.
  DateTime _readStart = DateTime.now();
  bool _sessionActive = false;
  bool _appActive = true;
  bool _routeCurrent = false;
  bool _changingChapter = false;
  Completer<void>? _chapterNavigationCompletion;

  /// 墨水屏整屏刷新计数器：每翻一页 +1，达到 [_ReaderState._einkRefreshInterval]
  /// 阈值（来自 [_preferences.einkRefreshInterval]）就调用一次海信 EPD 全刷压残影，
  /// 然后归零。仅在全局墨水屏模式开启时累加。
  int _einkPageCounter = 0;

  /// 墨水屏软件白闪显隐：[EinkRefreshService] 在厂商接口不可用时发请求，
  /// 这里盖一张全屏白帧再撤掉，迫使 EPD 控制器做一次全量刷新。
  bool _einkFlashVisible = false;
  Timer? _einkFlashTimer;

  /// 滚动模式下的墨水屏刷新累积：滚动没有“翻页”计数，改按滚动距离累积，
  /// 每滚够约 3 屏刷一次，避免滚动模式残影只增不减。
  double _einkScrollDistance = 0;
  double _einkLastScrollOffset = 0;

  /// 上一次已触发过切章刷新的章节 id：首章打开不闪，只有切章才刷。
  String? _lastEinkRefreshChapterId;

  /// Chapter-boundary transition handed to [ReaderPagedView]; see
  /// [ReaderChapterTurn]. Set by [_next] / [_prev] and cleared once the slide
  /// finishes, or when the chapter fails to load.
  // Note: .agents/notes/implemented/bug-fix/2026-10-15-reader-chapter-turn-animation.md
  ReaderChapterTurn? _chapterTurnRequest;

  /// Set while 从本段听 is waiting on a timeline fetch, so a repeated long-press
  /// cannot stack a second listening page (and a second player) on top.
  bool _openingListening = false;
  final LinkedHashMap<String, String> _chapterCache = LinkedHashMap();
  final Map<String, Future<_LoadedChapter>> _chapterRequests = {};
  final Map<String, int> _chapterCacheRevisions = {};
  final Map<String, Future<void>> _chapterRefreshes = {};
  Future<void>? _catalogFuture;
  late final ReaderHistory _history = ReaderHistory(_readerStore);
  late final ReaderDevice _device = widget.readerDevice ?? ReaderDevice();
  late final Future<void> _preferencesFuture;
  StreamSubscription<ReaderDeviceStatus>? _deviceSubscription;
  ReaderDeviceStatus _deviceStatus = ReaderDeviceStatus(time: DateTime.now());
  bool _deviceAvailable = false;
  bool _preferencesReady = false;
  bool _preferencesDirty = false;
  int _deviceGeneration = 0;
  int _brightnessGeneration = 0;

  /// 上下滑调亮度的浮层值（0–1），`null` = 隐藏；由手势直接喂给
  /// [ReaderBrightnessHud]，不经过 setState —— 整章重排太重，拖动跟不上。
  final ValueNotifier<double?> _brightnessHud = ValueNotifier<double?>(null);

  /// 这一轮亮度手势的起手亮度与起手 Y；null = 没在拖动。
  double? _brightnessGestureBase;
  double? _brightnessGestureStartY;

  /// 上一帧已经下发给原生侧的亮度，用于 1% 节流。
  double? _brightnessGestureSent;

  int _fontGeneration = 0;
  String? _fontFamily;
  final _viewportKey = GlobalKey();
  final _bottomControlsKey = GlobalKey();
  final _classicControlsKey = GlobalKey();
  final _readerCapsuleKey = GlobalKey();
  ScaffoldFeatureController<SnackBar, SnackBarClosedReason>? _readerNotice;
  String? _readerToastMessage;
  bool _readerToastImmediateDismiss = false;
  Timer? _readerToastTimer;
  bool? _readerNoticeClassic;
  final _pagedKey = GlobalKey<ReaderPagedViewState>();
  ReaderChapterLayout? _chapterLayout;
  ReaderPageMode? _layoutMode;
  int _layoutRevision = 0;

  /// Bumped whenever [_ideas] changes. Cached layouts remember the revision they
  /// were measured with, so a chapter is re-measured once its paragraph bubbles
  /// arrive even though the text, font and viewport are unchanged.
  int _ideasRevision = 0;
  int _layoutIdeasRevision = -1;

  /// Whether the cached layout was measured with bubbles visible. Toggling
  /// the 段评气泡 switch must re-measure: the bubble placeholders change
  /// the text layout, so the cached layout is not reusable across a toggle.
  bool _layoutBubblesVisible = true;

  /// Paragraph ids of this chapter carrying a locally saved 划线.
  Set<int> _underlines = const {};

  /// Locally saved character-range 划线 of this chapter (the selection-model
  /// records; paragraph ones live in [_underlines]).
  List<ReaderRangeUnderline> _rangeUnderlines = const [];

  /// The live text selection — a whole paragraph right after a long press,
  /// then reshaped character-by-character by dragging a handle. Cleared on an
  /// outside tap, a scroll or a page turn, like the official selection.
  // Note: 选区模型（坐标空间、几何注册表、非模态操作条）—
  // 见 .agents/notes/implemented/feature/2026-09-19-reader-selection-model.md
  ReaderTextSelection? _selection;

  /// Palette plus hit-test registry, rebuilt per layout so stale blocks can
  /// never answer a drag from the previous chapter.
  ReaderSelectionScope? _marksScope;
  ReaderChapterLayout? _marksScopeLayout;
  final _selectionOverlayKey = GlobalKey();

  /// True while the action bar is up in the page overlay. It is non-modal —
  /// the official PopupWindow is too — so the drag handles stay touchable
  /// while it shows, and a tap outside it cancels the selection.
  bool _selectionBarOpen = false;

  /// The long-press point or the handle position at drag end.
  Offset _selectionBarAnchor = Offset.zero;

  /// True while a long-press drag is reshaping the selection without the
  /// finger ever having grabbed a handle (官方不抬手拖动).
  bool _longPressDragging = false;

  int _underlineRevision = 0;
  int _layoutUnderlineRevision = -1;
  int _textOffset = 0;
  int _pageIndex = 0;
  Map<String, dynamic>? _savedPosition;
  bool _needsRestore = true;
  bool _requestedStartAtEnd = false;

  List<ReaderBookmark> _pageBookmarks = const [];
  int _pageBookmarksGeneration = 0;
  Future<BookDetail>? _readerBookDetailFuture;

  ReaderBookmarkStore get _bookmarkStore =>
      widget.bookmarkStore ?? ReaderBookmarkStore.instance;

  ReaderStore get _readerStore => widget.readerStore ?? LibraryStore.instance;

  // Note: Route/lifecycle ownership and SDK 36 compatibility; see
  // .agents/notes/implemented/bug-fix/2026-10-12-reader-system-bars.md.
  // The paragraph-ideas sheet is the reader's own modal (#57): opening it
  // pushes a route, which would otherwise flip [_routeCurrent] off and
  // bring the status bar back. While the sheet is open the viewer is still
  // reading, so immersive stays on; other routes still release it.
  bool _ideasSheetOpen = false;

  DateTime _desktopWheelAt = DateTime.fromMillisecondsSinceEpoch(0);
}
