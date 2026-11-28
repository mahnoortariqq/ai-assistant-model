import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

// Local AI server address.
const String kServerUrl = 'http://127.0.0.1:8080';

const String kSystemPrompt =
    'You are a friendly, accurate and helpful AI assistant. '
    'Always focus on answering the latest user question. '
    'Use previous messages only when they are relevant to the current question. '
    'Do not repeat previous answers unless asked. '
    'Follow all instructions and constraints carefully. '
    'Check your answer before responding. '
    'If you do not know something, say so honestly. '
    '/no_think';

const String kGreeting = 'Hi there! 👋 How can I help you today?';

// Number of previous messages sent to the model.
const int kMaxHistory = 6;

// Accent colors.
const List<Color> kSwatches = [
  Colors.teal,
  Colors.blue,
  Colors.indigo,
  Colors.purple,
  Colors.pink,
  Colors.orange,
  Colors.green,
];

// ---------------------------------------------------------------------------
// Theme settings
// ---------------------------------------------------------------------------

class ThemeController extends ChangeNotifier {
  ThemeMode mode = ThemeMode.system;
  Color seed = Colors.teal;
  bool pureBlack = false;

  Future<void> load() async {
    try {
      final p = await SharedPreferences.getInstance();

      final m = (p.getInt('theme_mode') ?? 0).clamp(0, 2);
      mode = ThemeMode.values[m];

      final s = p.getInt('theme_seed');

      if (s != null) {
        seed = kSwatches.firstWhere(
          (c) => c.toARGB32() == s,
          orElse: () => Colors.teal,
        );
      }

      pureBlack = p.getBool('pure_black') ?? false;
    } catch (_) {}
  }

  Future<void> _save() async {
    try {
      final p = await SharedPreferences.getInstance();

      await p.setInt('theme_mode', mode.index);
      await p.setInt('theme_seed', seed.toARGB32());
      await p.setBool('pure_black', pureBlack);
    } catch (_) {}
  }

  void setMode(ThemeMode m) {
    mode = m;
    notifyListeners();
    _save();
  }

  void setSeed(Color c) {
    seed = c;
    notifyListeners();
    _save();
  }

  void setPureBlack(bool v) {
    pureBlack = v;
    notifyListeners();
    _save();
  }
}

final ThemeController themeController = ThemeController();

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  await themeController.load();

  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  ThemeData _theme(Brightness brightness) {
    final base = ThemeData(
      colorSchemeSeed: themeController.seed,
      brightness: brightness,
      useMaterial3: true,
    );

    if (brightness == Brightness.dark && themeController.pureBlack) {
      return base.copyWith(
        scaffoldBackgroundColor: Colors.black,
        appBarTheme: const AppBarTheme(backgroundColor: Colors.black),
        drawerTheme: const DrawerThemeData(backgroundColor: Colors.black),
      );
    }

    return base;
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: themeController,
      builder: (context, _) {
        return MaterialApp(
          title: 'My AI Chat',
          debugShowCheckedModeBanner: false,
          theme: _theme(Brightness.light),
          darkTheme: _theme(Brightness.dark),
          themeMode: themeController.mode,
          home: const ChatScreen(),
        );
      },
    );
  }
}

// ---------------------------------------------------------------------------
// Data models
// ---------------------------------------------------------------------------

class ChatMessage {
  String text;
  final bool isUser;
  final bool isError;

  ChatMessage(this.text, {required this.isUser, this.isError = false});

  Map<String, dynamic> toJson() => {'t': text, 'u': isUser};

  factory ChatMessage.fromJson(Map<String, dynamic> j) =>
      ChatMessage(j['t'] as String, isUser: j['u'] as bool);
}

class Conversation {
  final String id;
  String title;
  DateTime updatedAt;
  final List<ChatMessage> messages;

  Conversation({
    required this.id,
    required this.title,
    required this.updatedAt,
    required this.messages,
  });

  factory Conversation.fresh() => Conversation(
    id: DateTime.now().microsecondsSinceEpoch.toString(),
    title: 'New chat',
    updatedAt: DateTime.now(),
    messages: [ChatMessage(kGreeting, isUser: false)],
  );

  bool get hasUserMessage => messages.any((m) => m.isUser);

  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'updated': updatedAt.millisecondsSinceEpoch,
    'messages': messages
        .where((m) => m.text.isNotEmpty && !m.isError)
        .map((m) => m.toJson())
        .toList(),
  };

  factory Conversation.fromJson(Map<String, dynamic> j) => Conversation(
    id: j['id'] as String,
    title: j['title'] as String,
    updatedAt: DateTime.fromMillisecondsSinceEpoch(j['updated'] as int),
    messages: (j['messages'] as List)
        .map((e) => ChatMessage.fromJson(Map<String, dynamic>.from(e)))
        .toList(),
  );
}

// ---------------------------------------------------------------------------
// Date helpers
// ---------------------------------------------------------------------------

String _two(int n) => n.toString().padLeft(2, '0');

String _groupLabel(DateTime d) {
  final now = DateTime.now();

  final today = DateTime(now.year, now.month, now.day);
  final day = DateTime(d.year, d.month, d.day);

  final diff = today.difference(day).inDays;

  if (diff <= 0) return 'Today';
  if (diff == 1) return 'Yesterday';
  if (diff < 7) return 'Previous 7 days';

  return 'Older';
}

String _shortWhen(DateTime d) {
  final label = _groupLabel(d);

  if (label == 'Today' || label == 'Yesterday') {
    return '${_two(d.hour)}:${_two(d.minute)}';
  }

  return '${_two(d.day)}/${_two(d.month)}/${d.year}';
}

// ---------------------------------------------------------------------------
// Chat screen
// ---------------------------------------------------------------------------

class ChatScreen extends StatefulWidget {
  const ChatScreen({super.key});

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  List<Conversation> _chats = [];

  Conversation _current = Conversation.fresh();

  final TextEditingController _controller = TextEditingController();
  final ScrollController _scroll = ScrollController();

  bool _busy = false;
  bool _stopped = false;

  http.Client? _client;

  List<ChatMessage> get _messages => _current.messages;

  @override
  void initState() {
    super.initState();
    _loadChats();
  }

  @override
  void dispose() {
    _client?.close();
    _controller.dispose();
    _scroll.dispose();
    super.dispose();
  }

  // -------------------------------------------------------------------------
  // Storage
  // -------------------------------------------------------------------------

  Future<void> _loadChats() async {
    try {
      final prefs = await SharedPreferences.getInstance();

      final raw = prefs.getString('chats');

      if (raw != null) {
        final list = (jsonDecode(raw) as List)
            .map((e) => Conversation.fromJson(Map<String, dynamic>.from(e)))
            .toList();

        list.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));

        if (mounted) {
          setState(() => _chats = list);
        }
      }
    } catch (_) {}
  }

  Future<void> _saveAll() async {
    try {
      final prefs = await SharedPreferences.getInstance();

      await prefs.setString(
        'chats',
        jsonEncode(_chats.map((c) => c.toJson()).toList()),
      );
    } catch (_) {}
  }

  Future<void> _persist(Conversation convo) async {
    convo.updatedAt = DateTime.now();

    if (convo.hasUserMessage && !_chats.contains(convo)) {
      _chats.insert(0, convo);
    }

    _chats.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));

    if (mounted) {
      setState(() {});
    }

    await _saveAll();
  }

  // -------------------------------------------------------------------------
  // Helpers
  // -------------------------------------------------------------------------

  void _scrollToBottom({bool jump = false}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scroll.hasClients) return;

      final end = _scroll.position.maxScrollExtent;

      if (jump) {
        _scroll.jumpTo(end);
      } else {
        _scroll.animateTo(
          end,
          duration: const Duration(milliseconds: 250),
          curve: Curves.easeOut,
        );
      }
    });
  }

  String _clean(String raw) {
    var t = raw.replaceAll(RegExp(r'<think>[\s\S]*?</think>'), '');

    final open = t.indexOf('<think>');

    if (open != -1) {
      t = t.substring(0, open);
    }

    return t.trimLeft();
  }

  List<Map<String, String>> _buildHistory(Conversation convo, String newText) {
    final past = convo.messages
        .where((m) => m.text.isNotEmpty && !m.isError)
        .toList();

    final recent = past.length > kMaxHistory
        ? past.sublist(past.length - kMaxHistory)
        : past;

    return [
      {'role': 'system', 'content': kSystemPrompt},
      ...recent.map(
        (m) => {'role': m.isUser ? 'user' : 'assistant', 'content': m.text},
      ),
      {'role': 'user', 'content': newText},
    ];
  }

  void _stop() {
    if (!_busy) return;

    _stopped = true;
    _client?.close();
  }

  Future<void> _stopAndWait() async {
    if (!_busy) return;

    _stop();

    while (_busy) {
      await Future.delayed(const Duration(milliseconds: 50));
    }
  }

  void _applyStop(Conversation convo, ChatMessage reply) {
    if (reply.text.isEmpty) {
      convo.messages.remove(reply);
    }
  }

  // -------------------------------------------------------------------------
  // Chat actions
  // -------------------------------------------------------------------------

  Future<void> _newChat() async {
    await _stopAndWait();

    if (!mounted) return;

    setState(() {
      _current = Conversation.fresh();
    });

    _controller.clear();

    _scrollToBottom(jump: true);
  }

  Future<void> _openChat(Conversation c) async {
    await _stopAndWait();

    if (!mounted) return;

    setState(() {
      _current = c;
    });

    _scrollToBottom(jump: true);
  }

  Future<bool> _confirm(String title, String body) async {
    final r = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );

    return r ?? false;
  }

  Future<void> _deleteChat(Conversation c) async {
    final ok = await _confirm('Delete chat?', '"${c.title}" will be removed.');

    if (!ok || !mounted) return;

    if (identical(c, _current)) {
      await _stopAndWait();
    }

    if (!mounted) return;

    setState(() {
      _chats.remove(c);

      if (identical(c, _current)) {
        _current = Conversation.fresh();
      }
    });

    await _saveAll();
  }

  Future<void> _clearAll() async {
    final ok = await _confirm(
      'Delete all chats?',
      'Your whole chat history will be removed. This cannot be undone.',
    );

    if (!ok || !mounted) return;

    await _stopAndWait();

    if (!mounted) return;

    setState(() {
      _chats.clear();
      _current = Conversation.fresh();
    });

    await _saveAll();
  }

  // -------------------------------------------------------------------------
  // Send message
  // -------------------------------------------------------------------------

  Future<void> _send() async {
    final text = _controller.text.trim();

    if (text.isEmpty || _busy) return;

    final convo = _current;

    final history = _buildHistory(convo, text);

    final reply = ChatMessage('', isUser: false);

    setState(() {
      convo.messages.add(ChatMessage(text, isUser: true));

      convo.messages.add(reply);

      if (convo.title == 'New chat') {
        final oneLine = text.replaceAll(RegExp(r'\s+'), ' ');

        convo.title = oneLine.length > 40
            ? '${oneLine.substring(0, 40)}…'
            : oneLine;
      }

      _busy = true;
      _stopped = false;
    });

    _controller.clear();

    _scrollToBottom();

    await _persist(convo);

    if (!mounted) return;

    final client = http.Client();
    _client = client;

    try {
      final req = http.Request(
        'POST',
        Uri.parse('$kServerUrl/v1/chat/completions'),
      );

      req.headers['Content-Type'] = 'application/json';

      req.body = jsonEncode({
        'model': 'local-model',
        'messages': history,
        'temperature': 0.2,
        'max_tokens': 512,
        'stream': true,
        'chat_template_kwargs': {'enable_thinking': false},
      });

      final res = await client.send(req).timeout(const Duration(seconds: 120));

      if (res.statusCode != 200) {
        final errorBody = await res.stream.bytesToString();

        throw Exception('Server returned ${res.statusCode}: $errorBody');
      }

      String raw = '';

      final lines = res.stream
          .transform(utf8.decoder)
          .transform(const LineSplitter());

      await for (final line in lines) {
        if (_stopped) break;

        if (!line.startsWith('data:')) continue;

        final payload = line.substring(5).trim();

        if (payload == '[DONE]') break;

        try {
          final decoded = jsonDecode(payload);

          final choices = decoded['choices'];

          if (choices is! List || choices.isEmpty) {
            continue;
          }

          final delta = choices[0]['delta'];

          if (delta is! Map) continue;

          final piece = delta['content'];

          if (piece is String && piece.isNotEmpty) {
            raw += piece;

            if (!mounted) return;

            setState(() {
              reply.text = _clean(raw);
            });

            if (identical(convo, _current)) {
              _scrollToBottom(jump: true);
            }
          }
        } catch (_) {
          // Ignore non-content streaming chunks.
        }
      }

      if (mounted) {
        setState(() {
          if (_stopped) {
            _applyStop(convo, reply);
          } else if (reply.text.isEmpty) {
            reply.text =
                'The model returned an empty response. Please try again.';
          }
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          if (_stopped) {
            _applyStop(convo, reply);
          } else {
            convo.messages.remove(reply);

            convo.messages.add(
              ChatMessage(
                "Sorry, I couldn't reach the model. "
                "Please check whether the local server is running.\n\n"
                "Details: $e",
                isUser: false,
                isError: true,
              ),
            );
          }
        });
      }
    } finally {
      client.close();
      _client = null;

      if (mounted) {
        setState(() {
          _busy = false;
        });

        _scrollToBottom();
      }

      await _persist(convo);
    }
  }

  // -------------------------------------------------------------------------
  // Settings
  // -------------------------------------------------------------------------

  void _openSettings() {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (context) => const _AppearanceSheet(),
    );
  }

  // -------------------------------------------------------------------------
  // Drawer
  // -------------------------------------------------------------------------

  Widget _buildDrawer(BuildContext context) {
    final cs = Theme.of(context).colorScheme;

    final items = <Widget>[];

    String? lastLabel;

    for (final c in _chats) {
      final label = _groupLabel(c.updatedAt);

      if (label != lastLabel) {
        items.add(
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
            child: Text(
              label,
              style: Theme.of(context).textTheme.labelLarge
                  ?.copyWith(color: cs.primary),
            ),
          ),
        );

        lastLabel = label;
      }

      items.add(
        ListTile(
          selected: identical(c, _current),
          leading: const Icon(Icons.chat_bubble_outline),
          title: Text(c.title, maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: Text(_shortWhen(c.updatedAt)),
          trailing: IconButton(
            tooltip: 'Delete',
            icon: const Icon(Icons.delete_outline),
            onPressed: () => _deleteChat(c),
          ),
          onTap: () async {
            Navigator.pop(context);
            await _openChat(c);
          },
        ),
      );
    }

    return Drawer(
      child: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 8, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      'Chat history',
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                  ),
                  if (_chats.isNotEmpty)
                    TextButton(
                      onPressed: _clearAll,
                      child: const Text('Clear all'),
                    ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: () async {
                    Navigator.pop(context);
                    await _newChat();
                  },
                  icon: const Icon(Icons.add),
                  label: const Text('New chat'),
                ),
              ),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: items.isEmpty
                  ? const Center(
                      child: Padding(
                        padding: EdgeInsets.all(24),
                        child: Text(
                          'No saved chats yet.\nStart talking and they will appear here.',
                          textAlign: TextAlign.center,
                        ),
                      ),
                    )
                  : ListView(children: items),
            ),
          ],
        ),
      ),
    );
  }

  // -------------------------------------------------------------------------
  // Main UI
  // -------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;

    return Scaffold(
      appBar: AppBar(
        title: const Text('My AI Chat'),
        centerTitle: true,
        actions: [
          IconButton(
            tooltip: 'New chat',
            icon: const Icon(Icons.add_comment_outlined),
            onPressed: _newChat,
          ),
          IconButton(
            tooltip: 'Appearance',
            icon: const Icon(Icons.palette_outlined),
            onPressed: _openSettings,
          ),
        ],
      ),
      drawer: _buildDrawer(context),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: ListView.builder(
                controller: _scroll,
                padding: const EdgeInsets.all(12),
                itemCount: _messages.length,
                itemBuilder: (context, i) {
                  final m = _messages[i];

                  final thinking = !m.isUser && m.text.isEmpty;

                  return Align(
                    alignment: m.isUser
                        ? Alignment.centerRight
                        : Alignment.centerLeft,
                    child: Container(
                      constraints: BoxConstraints(
                        maxWidth: MediaQuery.of(context).size.width * 0.78,
                      ),
                      margin: const EdgeInsets.symmetric(vertical: 4),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 10,
                      ),
                      decoration: BoxDecoration(
                        color: m.isUser
                            ? cs.primary
                            : m.isError
                            ? cs.errorContainer
                            : cs.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(18),
                      ),
                      child: thinking
                          ? ThinkingIndicator(color: cs.onSurfaceVariant)
                          : SelectableText(
                              m.text,
                              style: TextStyle(
                                color: m.isUser
                                    ? cs.onPrimary
                                    : m.isError
                                    ? cs.onErrorContainer
                                    : cs.onSurface,
                              ),
                            ),
                    ),
                  );
                },
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _controller,
                      minLines: 1,
                      maxLines: 4,
                      textInputAction: TextInputAction.send,
                      onSubmitted: (_) => _send(),
                      decoration: InputDecoration(
                        hintText: 'Type a message...',
                        filled: true,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(24),
                          borderSide: BorderSide.none,
                        ),
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 18,
                          vertical: 12,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  IconButton.filled(
                    tooltip: _busy ? 'Stop' : 'Send',
                    onPressed: _busy ? _stop : _send,
                    icon: Icon(_busy ? Icons.stop_rounded : Icons.send),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Appearance settings
// ---------------------------------------------------------------------------

class _AppearanceSheet extends StatelessWidget {
  const _AppearanceSheet();

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: ListenableBuilder(
        listenable: themeController,
        builder: (context, _) {
          final cs = Theme.of(context).colorScheme;

          return SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Appearance',
                  style: Theme.of(context).textTheme.titleLarge,
                ),
                const SizedBox(height: 16),
                const Text('Theme'),
                const SizedBox(height: 8),
                SizedBox(
                  width: double.infinity,
                  child: SegmentedButton<ThemeMode>(
                    segments: const [
                      ButtonSegment(
                        value: ThemeMode.system,
                        label: Text('System'),
                        icon: Icon(Icons.brightness_auto),
                      ),
                      ButtonSegment(
                        value: ThemeMode.light,
                        label: Text('Light'),
                        icon: Icon(Icons.light_mode_outlined),
                      ),
                      ButtonSegment(
                        value: ThemeMode.dark,
                        label: Text('Dark'),
                        icon: Icon(Icons.dark_mode_outlined),
                      ),
                    ],
                    selected: {themeController.mode},
                    onSelectionChanged: (s) {
                      themeController.setMode(s.first);
                    },
                  ),
                ),
                const SizedBox(height: 8),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Pure black (dark mode)'),
                  subtitle: const Text('True black background, great for OLED'),
                  value: themeController.pureBlack,
                  onChanged: themeController.setPureBlack,
                ),
                const SizedBox(height: 8),
                const Text('Accent color'),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 12,
                  runSpacing: 12,
                  children: [
                    for (final c in kSwatches)
                      GestureDetector(
                        onTap: () => themeController.setSeed(c),
                        child: Container(
                          width: 40,
                          height: 40,
                          decoration: BoxDecoration(
                            color: c,
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: themeController.seed == c
                                  ? cs.onSurface
                                  : Colors.transparent,
                              width: 3,
                            ),
                          ),
                          child: themeController.seed == c
                              ? const Icon(Icons.check, color: Colors.white)
                              : null,
                        ),
                      ),
                  ],
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Thinking indicator
// ---------------------------------------------------------------------------

class ThinkingIndicator extends StatefulWidget {
  final Color color;

  const ThinkingIndicator({super.key, required this.color});

  @override
  State<ThinkingIndicator> createState() => _ThinkingIndicatorState();
}

class _ThinkingIndicatorState extends State<ThinkingIndicator>
    with SingleTickerProviderStateMixin {
  late final AnimationController _anim = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1200),
  )..repeat();

  @override
  void dispose() {
    _anim.dispose();
    super.dispose();
  }

  double _opacity(int index, double t) {
    final phase = (t - index * 0.2) % 1.0;

    final wave = phase < 0.5 ? phase * 2 : (1 - phase) * 2;

    return 0.25 + 0.75 * wave;
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _anim,
      builder: (context, _) {
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Thinking',
              style: TextStyle(
                color: widget.color,
                fontStyle: FontStyle.italic,
              ),
            ),
            const SizedBox(width: 6),
            for (int i = 0; i < 3; i++)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2),
                child: Opacity(
                  opacity: _opacity(i, _anim.value),
                  child: Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: widget.color,
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}
