import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const ReaderApp());
}

class ReaderApp extends StatelessWidget {
  const ReaderApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Reader',
        debugShowCheckedModeBanner: false,
        themeMode: ThemeMode.system,
        theme: ThemeData(colorSchemeSeed: Colors.indigo, useMaterial3: true),
        darkTheme: ThemeData(
          colorSchemeSeed: Colors.indigo,
          brightness: Brightness.dark,
          useMaterial3: true,
        ),
        home: const LibraryPage(),
      );
}

// ---------------------------------------------------------------- data

class Book {
  Book(this.path, this.page, this.total, this.opened);
  String path;
  int page; // 0-based
  int total;
  int opened;

  String get name => path.split('/').last;
  bool get isPdf => path.toLowerCase().endsWith('.pdf');

  Map<String, dynamic> toJson() => {'p': path, 'g': page, 't': total, 'o': opened};
  factory Book.fromJson(Map<String, dynamic> j) => Book(j['p'], j['g'], j['t'], j['o']);
}

class Store {
  static Future<List<Book>> load() async {
    final sp = await SharedPreferences.getInstance();
    final raw = sp.getString('books');
    if (raw == null) return [];
    final list = (jsonDecode(raw) as List).map((e) => Book.fromJson(e)).toList();
    list.sort((a, b) => b.opened.compareTo(a.opened));
    return list;
  }

  static Future<void> save(List<Book> books) async {
    final sp = await SharedPreferences.getInstance();
    await sp.setString('books', jsonEncode(books.map((b) => b.toJson()).toList()));
  }
}

// ------------------------------------------------------------- library

class LibraryPage extends StatefulWidget {
  const LibraryPage({super.key});
  @override
  State<LibraryPage> createState() => _LibraryPageState();
}

class _LibraryPageState extends State<LibraryPage> {
  List<Book> books = [];

  @override
  void initState() {
    super.initState();
    refresh();
  }

  Future<void> refresh() async {
    final b = await Store.load();
    if (mounted) setState(() => books = b);
  }

  void toast(String msg) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));

  Future<void> pick() async {
    final res = await FilePicker.platform.pickFiles(type: FileType.any);
    final path = res?.files.single.path;
    if (path == null) return;
    final low = path.toLowerCase();
    if (!(low.endsWith('.pdf') || low.endsWith('.cbz') || low.endsWith('.zip'))) {
      toast('Abhi sirf PDF aur CBZ supported hai');
      return;
    }
    final name = path.split('/').last;
    var book = books.where((b) => b.name == name).firstOrNull;
    if (book == null) {
      book = Book(path, 0, 0, 0);
      books.add(book);
    } else {
      book.path = path;
    }
    await open(book);
  }

  Future<void> open(Book b) async {
    if (!await File(b.path).exists()) {
      toast('File nahi mili. "Open file" se dobara chuno');
      return;
    }
    b.opened = DateTime.now().millisecondsSinceEpoch;
    await Store.save(books);
    if (!mounted) return;
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => b.isPdf ? PdfReaderPage(book: b) : ComicReaderPage(book: b),
      ),
    );
    await Store.save(books);
    refresh();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Library')),
      body: books.isEmpty
          ? const Center(
              child: Text('Koi book nahi hai.\nNeeche "Open file" dabao.',
                  textAlign: TextAlign.center),
            )
          : ListView.builder(
              itemCount: books.length,
              itemBuilder: (_, i) {
                final b = books[i];
                return Dismissible(
                  key: ValueKey(b.path),
                  background: Container(color: Colors.red),
                  onDismissed: (_) async {
                    books.removeAt(i);
                    await Store.save(books);
                    setState(() {});
                  },
                  child: ListTile(
                    leading: Icon(b.isPdf ? Icons.picture_as_pdf : Icons.collections_bookmark),
                    title: Text(b.name, maxLines: 2, overflow: TextOverflow.ellipsis),
                    subtitle: Text(b.total > 0 ? 'Page ${b.page + 1} / ${b.total}' : 'Naya'),
                    onTap: () => open(b),
                  ),
                );
              },
            ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: pick,
        icon: const Icon(Icons.add),
        label: const Text('Open file'),
      ),
    );
  }
}

// --------------------------------------------------- full screen frame

/// Immersive full screen + tap to show/hide the top bar and page slider.
class ReaderFrame extends StatefulWidget {
  const ReaderFrame({
    super.key,
    required this.title,
    required this.child,
    required this.current,
    required this.total,
    required this.onJump,
    this.actions = const [],
    this.onTapLeft,
    this.onTapRight,
  });

  final String title;
  final Widget child;
  final int current; // 0-based
  final int total;
  final ValueChanged<int> onJump;
  final List<Widget> actions;
  final VoidCallback? onTapLeft;
  final VoidCallback? onTapRight;

  @override
  State<ReaderFrame> createState() => _ReaderFrameState();
}

class _ReaderFrameState extends State<ReaderFrame> {
  bool showUi = false;
  double? drag;
  int pointers = 0;
  Offset? downPos;
  Duration downAt = Duration.zero;

  @override
  void initState() {
    super.initState();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  }

  @override
  void dispose() {
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  void _tap(PointerUpEvent e, double width) {
    final d = downPos;
    downPos = null;
    if (d == null) return;
    if ((e.position - d).distance > 12) return;
    if ((e.timeStamp - downAt).inMilliseconds > 300) return;
    final x = e.position.dx / width;
    if (widget.onTapLeft != null && x < 0.25) {
      widget.onTapLeft!();
    } else if (widget.onTapRight != null && x > 0.75) {
      widget.onTapRight!();
    } else {
      setState(() => showUi = !showUi);
    }
  }

  @override
  Widget build(BuildContext context) {
    final width = MediaQuery.of(context).size.width;
    const white = TextStyle(color: Colors.white);
    final last = widget.total > 1 ? widget.total - 1.0 : 1.0;
    final value = (drag ?? widget.current.toDouble()).clamp(0.0, last).toDouble();

    return Stack(
      children: [
        Positioned.fill(
          child: Listener(
            behavior: HitTestBehavior.translucent,
            onPointerDown: (e) {
              pointers++;
              downPos = pointers == 1 ? e.position : null;
              downAt = e.timeStamp;
            },
            onPointerUp: (e) {
              pointers = pointers > 0 ? pointers - 1 : 0;
              _tap(e, width);
            },
            onPointerCancel: (_) {
              pointers = 0;
              downPos = null;
            },
            child: widget.child,
          ),
        ),
        if (showUi)
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: Material(
              color: Colors.black87,
              child: SafeArea(
                bottom: false,
                child: Row(
                  children: [
                    const BackButton(color: Colors.white),
                    Expanded(
                      child: Text(widget.title,
                          maxLines: 1, overflow: TextOverflow.ellipsis, style: white),
                    ),
                    ...widget.actions,
                  ],
                ),
              ),
            ),
          ),
        if (showUi && widget.total > 1)
          Positioned(
            bottom: 0,
            left: 0,
            right: 0,
            child: Material(
              color: Colors.black87,
              child: SafeArea(
                top: false,
                child: Row(
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(left: 16),
                      child: Text('${value.round() + 1} / ${widget.total}', style: white),
                    ),
                    Expanded(
                      child: Slider(
                        value: value,
                        min: 0,
                        max: last,
                        onChanged: (v) => setState(() => drag = v),
                        onChangeEnd: (v) {
                          widget.onJump(v.round());
                          setState(() => drag = null);
                        },
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }
}

// ----------------------------------------------------------------- PDF

class PdfReaderPage extends StatefulWidget {
  const PdfReaderPage({super.key, required this.book});
  final Book book;
  @override
  State<PdfReaderPage> createState() => _PdfReaderPageState();
}

class _PdfReaderPageState extends State<PdfReaderPage> {
  final controller = PdfViewerController();
  late int page = widget.book.page;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.grey.shade800,
      body: ReaderFrame(
        title: widget.book.name,
        current: page,
        total: widget.book.total,
        onJump: (i) => controller.goToPage(pageNumber: i + 1),
        child: PdfViewer.file(
          widget.book.path,
          controller: controller,
          initialPageNumber: widget.book.page + 1,
          params: PdfViewerParams(
            onViewerReady: (doc, c) {
              widget.book.total = doc.pages.length;
              if (mounted) setState(() {});
            },
            onPageChanged: (n) {
              if (n == null) return;
              widget.book.page = n - 1;
              setState(() => page = n - 1);
            },
          ),
        ),
      ),
    );
  }
}

// ----------------------------------------------------------- CBZ comics

bool _isImage(String name) {
  final n = name.toLowerCase();
  final base = n.split('/').last;
  if (n.startsWith('__macosx') || base.startsWith('.')) return false;
  return n.endsWith('.jpg') ||
      n.endsWith('.jpeg') ||
      n.endsWith('.png') ||
      n.endsWith('.webp') ||
      n.endsWith('.gif');
}

int _natural(String a, String b) {
  final re = RegExp(r'(\d+)|(\D+)');
  final x = re.allMatches(a.toLowerCase()).map((m) => m[0]!).toList();
  final y = re.allMatches(b.toLowerCase()).map((m) => m[0]!).toList();
  for (var i = 0; i < x.length && i < y.length; i++) {
    final p = int.tryParse(x[i]);
    final q = int.tryParse(y[i]);
    final c = (p != null && q != null) ? p.compareTo(q) : x[i].compareTo(y[i]);
    if (c != 0) return c;
  }
  return x.length.compareTo(y.length);
}

class ComicReaderPage extends StatefulWidget {
  const ComicReaderPage({super.key, required this.book});
  final Book book;
  @override
  State<ComicReaderPage> createState() => _ComicReaderPageState();
}

class _ComicReaderPageState extends State<ComicReaderPage> {
  List<ArchiveFile> pages = [];
  InputFileStream? _input;
  late PageController pc;
  int page = 0;
  bool rtl = false;
  bool zoomed = false;
  bool loading = true;
  String? error;

  @override
  void initState() {
    super.initState();
    page = widget.book.page;
    pc = PageController(initialPage: page);
    _load();
  }

  @override
  void dispose() {
    pc.dispose();
    _input?.close();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final sp = await SharedPreferences.getInstance();
      rtl = sp.getBool('rtl') ?? false;
      final input = InputFileStream(widget.book.path);
      _input = input;
      final archive = ZipDecoder().decodeStream(input);
      final files = archive.where((f) => f.isFile && _isImage(f.name)).toList()
        ..sort((a, b) => _natural(a.name, b.name));
      if (files.isEmpty) throw 'Is file me koi image nahi mili';
      widget.book.total = files.length;
      if (page >= files.length) page = 0;
      pages = files;
    } catch (e) {
      error = '$e';
    }
    if (mounted) setState(() => loading = false);
  }

  Future<void> _toggleRtl() async {
    setState(() => rtl = !rtl);
    final sp = await SharedPreferences.getInstance();
    await sp.setBool('rtl', rtl);
  }

  void _go(int delta) {
    final t = (page + delta).clamp(0, pages.length - 1);
    pc.animateToPage(t, duration: const Duration(milliseconds: 200), curve: Curves.easeOut);
  }

  @override
  Widget build(BuildContext context) {
    if (loading) {
      return const Scaffold(
        backgroundColor: Colors.black,
        body: Center(child: CircularProgressIndicator()),
      );
    }
    if (error != null) {
      return Scaffold(
        appBar: AppBar(),
        body: Center(child: Padding(padding: const EdgeInsets.all(24), child: Text(error!))),
      );
    }
    return Scaffold(
      backgroundColor: Colors.black,
      body: ReaderFrame(
        title: widget.book.name,
        current: page,
        total: pages.length,
        onJump: (i) => pc.jumpToPage(i),
        onTapLeft: () => _go(rtl ? 1 : -1),
        onTapRight: () => _go(rtl ? -1 : 1),
        actions: [
          IconButton(
            tooltip: 'Manga mode (right to left)',
            color: rtl ? Colors.amber : Colors.white,
            icon: const Icon(Icons.swap_horiz),
            onPressed: _toggleRtl,
          ),
        ],
        child: PageView.builder(
          controller: pc,
          reverse: rtl,
          physics: zoomed ? const NeverScrollableScrollPhysics() : const PageScrollPhysics(),
          itemCount: pages.length,
          onPageChanged: (i) {
            widget.book.page = i;
            setState(() => page = i);
          },
          itemBuilder: (_, i) => _ComicPage(
            key: ValueKey(i),
            file: pages[i],
            onZoom: (z) {
              if (z != zoomed) setState(() => zoomed = z);
            },
          ),
        ),
      ),
    );
  }
}

class _ComicPage extends StatefulWidget {
  const _ComicPage({super.key, required this.file, required this.onZoom});
  final ArchiveFile file;
  final ValueChanged<bool> onZoom;
  @override
  State<_ComicPage> createState() => _ComicPageState();
}

class _ComicPageState extends State<_ComicPage> {
  final tc = TransformationController();
  Uint8List? bytes;

  @override
  void initState() {
    super.initState();
    Future(() {
      try {
        final raw = widget.file.readBytes();
        if (raw == null) return;
        final b = Uint8List.fromList(raw);
        if (mounted) setState(() => bytes = b);
      } catch (_) {}
    });
  }

  @override
  void dispose() {
    tc.dispose();
    super.dispose();
  }

  void _zoomChanged() => widget.onZoom(tc.value.getMaxScaleOnAxis() > 1.02);

  @override
  Widget build(BuildContext context) {
    if (bytes == null) return const Center(child: CircularProgressIndicator());
    return InteractiveViewer(
      transformationController: tc,
      minScale: 1,
      maxScale: 5,
      onInteractionUpdate: (_) => _zoomChanged(),
      onInteractionEnd: (_) => _zoomChanged(),
      child: Center(
        child: Image.memory(bytes!, fit: BoxFit.contain, gaplessPlayback: true, cacheWidth: 2048),
      ),
    );
  }
}
