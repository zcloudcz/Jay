import 'dart:async';

import 'package:calltype_core/search/message_search.dart';
import 'package:calltype_core/search/search_query.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../l10n/l10n.dart';
import 'ask_controller.dart';
import 'ask_review_screen.dart';
import 'search_controller.dart';
import 'search_problem_label.dart';

class SearchScreen extends StatefulWidget {
  const SearchScreen({
    super.key,
    required this.database,
    required this.myIdentityId,
    required this.conversationTitle,
    required this.senderName,
    required this.onOpen,
    this.conversationId,
    this.threadRootId,
    this.threadTitle,
    this.selfNames = const [],
    this.ask,
    this.connection,
    this.isOnline,
    this.onBotOpen,
    this.onOpenContainer,
    this.debounce = const Duration(milliseconds: 250),
  });

  final AppDatabase database;
  final String myIdentityId;
  final String? conversationId;
  final String? threadRootId;
  final String? threadTitle;
  final List<String> selfNames;
  final String Function(String conversationId) conversationTitle;
  final String Function(String senderId) senderName;
  final void Function(SearchHit hit) onOpen;
  final void Function(SearchHit hit)? onOpenContainer;
  final AskController Function()? ask;
  final Listenable? connection;
  final bool Function()? isOnline;
  final void Function(String botId)? onBotOpen;
  final Duration debounce;

  @override
  State<SearchScreen> createState() => _SearchScreenState();
}

class _SearchScreenState extends State<SearchScreen> {
  final _field = TextEditingController();
  final _focus = FocusNode();
  late final MessageSearchController _search;
  Timer? _timer;
  int _suggestionRequest = 0;
  bool _failed = false;
  bool _opening = false;
  List<(String, String)> _suggestions = const [];
  static const _filters = ['from', 'in', 'before', 'after', 'has'];
  // Tokenize quoted phrases as a unit so their contents cannot grow filter
  // suggestions. This also handles a filter with an unfinished quote.
  static final _tokens = RegExp(r'(?:[^\s"]|"[^"]*(?:"|$))+');
  static final _filter = RegExp(
    r'^(from|in|before|after|has):(.*)$',
    caseSensitive: false,
    dotAll: true,
  );

  Match? _activeFilter(String input) {
    final token = _tokens.allMatches(input).lastOrNull;
    return token?.end == input.length ? _filter.firstMatch(token![0]!) : null;
  }

  @override
  void initState() {
    super.initState();
    _search = MessageSearchController(
      database: widget.database,
      selfIdentityId: widget.myIdentityId,
      selfNames: widget.selfNames,
      scope: widget.conversationId == null
          ? null
          : SearchScope(
              conversationId: widget.conversationId!,
              threadRootId: widget.threadRootId,
            ),
    );
    widget.connection?.addListener(_connectionChanged);
  }

  void _connectionChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    widget.connection?.removeListener(_connectionChanged);
    _timer?.cancel();
    _search.dispose();
    _focus.dispose();
    _field.dispose();
    super.dispose();
  }

  void _changed(String value) {
    _timer?.cancel();
    setState(() => _suggestions = const []);
    _timer = Timer(widget.debounce, () => _run(value));
  }

  Future<void> _run(String value) async {
    if (!mounted) return;
    final request = ++_suggestionRequest;
    setState(() {
      _suggestions = const [];
      _failed = false;
    });
    try {
      await _search.search(value);
      if (!mounted || request != _suggestionRequest || value != _field.text) {
        return;
      }
      final filter = _activeFilter(value);
      if (filter != null) {
        final suggestions = await _filterSuggestions(filter);
        if (!mounted || request != _suggestionRequest || value != _field.text) {
          return;
        }
        setState(() => _suggestions = suggestions);
      }
    } catch (_) {
      if (mounted && request == _suggestionRequest) {
        setState(() => _failed = true);
      }
    }
  }

  Future<List<(String, String)>> _filterSuggestions(Match filter) async {
    final name = filter[1]!.toLowerCase();
    final value = filter[2]!;
    if (name == 'after' || name == 'before') {
      return [
        for (final date in [
          'today',
          'yesterday',
          if (name == 'after') ...['7d', '30d'],
          DateFormat('yyyy-MM-dd', 'en').format(DateTime.now()),
        ])
          if (date.startsWith(value)) (date, date),
      ];
    }
    final suggestions = await _search.suggestions(
      value.replaceFirst(RegExp(r'^space:|^[@#]'), '').replaceAll('"', ''),
    );
    String quoted(String text) => '"${text.replaceAll('"', '')}"';
    return switch (name) {
      'from' => [
        if ('me'.startsWith(value)) ('me', 'me'),
        for (final person in suggestions.people)
          (
            person.handle ?? quoted(person.label),
            [
              person.label,
              person.handle,
            ].whereType<String>().toSet().join(' · '),
          ),
      ],
      'in' => [
        for (final token in ['home', 'thread'])
          if (token.startsWith(value)) (token, token),
        if (!value.startsWith('space:'))
          for (final chat in suggestions.conversations)
            (
              quoted(chat.title),
              [
                _search.directory?.spaceNames[chat.spaceId],
                chat.title,
                _search.directory?.people[chat.id]?.handle,
              ].whereType<String>().join(' / '),
            ),
        if (value.isEmpty || value.startsWith('space:'))
          for (final space
              in _search.directory?.spaceNames.values.toSet() ?? <String>{})
            if (foldForSearch(space).contains(
              foldForSearch(
                value.replaceFirst('space:', '').replaceAll('"', ''),
              ),
            ))
              ('space:${quoted(space)}', 'space: $space'),
      ],
      _ => [for (final kind in suggestions.has) (kind.name, kind.name)],
    };
  }

  void _insert(String text) {
    _field.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    _focus.requestFocus();
    _changed(text);
  }

  Future<void> _ask() async {
    final create = widget.ask;
    if (create == null || _opening) return;
    _timer?.cancel();
    setState(() => _opening = true);
    final controller = create();
    final botId = await Navigator.of(context).push<String>(
      MaterialPageRoute(
        builder: (_) => AskReviewScreen(
          controller: controller,
          input: _field.text,
          scope: _search.scope,
          connection: widget.connection,
          isOnline: widget.isOnline,
          disposeController: true,
        ),
      ),
    );
    if (!mounted) return;
    setState(() => _opening = false);
    if (botId != null) widget.onBotOpen?.call(botId);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return Scaffold(
      appBar: AppBar(title: Text(l.searchLocal)),
      body: SafeArea(
        child: ListenableBuilder(
          listenable: _search,
          builder: (context, _) => Column(
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: TextField(
                  key: const ValueKey('search-field'),
                  controller: _field,
                  focusNode: _focus,
                  autofocus: true,
                  textInputAction: TextInputAction.search,
                  decoration: InputDecoration(hintText: l.searchHint),
                  onChanged: _changed,
                  onSubmitted: (value) {
                    _timer?.cancel();
                    if (SearchQuery.parse(value, now: DateTime.now()).isAsk &&
                        widget.ask != null) {
                      unawaited(_ask());
                    } else {
                      unawaited(_run(value));
                    }
                  },
                ),
              ),
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    Wrap(
                      spacing: 8,
                      children: [
                        if (_search.scope case final scope?)
                          InputChip(
                            label: Text(
                              [
                                widget.conversationTitle(scope.conversationId),
                                if (scope.threadRootId case final root?)
                                  widget.threadTitle ??
                                      _search.directory?.threadTitle(
                                        scope.conversationId,
                                        root,
                                      ) ??
                                      l.threadUntitled,
                              ].join(' / '),
                            ),
                            onDeleted: () {
                              _timer?.cancel();
                              _search.setScope(null);
                              unawaited(_run(_field.text));
                            },
                          ),
                        for (final filter in _filters)
                          ActionChip(
                            label: Text('$filter:'),
                            onPressed: () => _insert(
                              '${_field.text.trimRight()}${_field.text.trim().isEmpty ? '' : ' '}$filter:',
                            ),
                          ),
                        if (widget.ask != null)
                          ActionChip(
                            label: Text(l.searchAsk),
                            avatar: const Icon(Icons.smart_toy_outlined),
                            onPressed: _opening ? null : _ask,
                          ),
                      ],
                    ),
                    if (_activeFilter(_field.text) case final match?
                        when _suggestions.isNotEmpty)
                      Wrap(
                        spacing: 8,
                        children: [
                          for (final (value, label) in _suggestions)
                            ActionChip(
                              label: Text(label),
                              onPressed: () => _insert(
                                '${_field.text.substring(0, _field.text.length - match[2]!.length)}$value ',
                              ),
                            ),
                        ],
                      ),
                    if (widget.isOnline?.call() == false) Text(l.offlineCached),
                    for (final problem in _search.problems)
                      Text(
                        '${problem.token} · ${searchProblemLabel(l, problem.kind)}',
                      ),
                    if (_failed)
                      TextButton(
                        onPressed: () => _run(_field.text),
                        child: Text(l.commonRetry),
                      )
                    else if (_search.searching)
                      const LinearProgressIndicator()
                    else if (_search.isAsk)
                      Text(l.searchAskReview)
                    else if (_field.text.trim().isEmpty)
                      Text(l.searchPrompt)
                    else if (_search.rows.isEmpty)
                      Semantics(
                        liveRegion: true,
                        child: Text(l.searchNoResults),
                      )
                    else ...[
                      Semantics(
                        liveRegion: true,
                        child: Text(
                          _search.truncated
                              ? '${l.searchResultsLimited(_search.rows.length)} ${l.searchRefine}'
                              : l.searchCount(
                                  NumberFormat.decimalPattern(
                                    l.localeName,
                                  ).format(_search.rows.length),
                                ),
                        ),
                      ),
                      ..._results(context),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Iterable<Widget> _results(BuildContext context) sync* {
    final l = context.l10n;
    final groups = <(String, String?), List<SearchResultRow>>{};
    for (final row in _search.rows) {
      final hit = row.hit;
      (groups[(hit.conversationId, hit.threadRootId)] ??= []).add(row);
    }
    // The core returns newest first. Maintain that order within each
    // timeline and order the timelines by their latest match.
    for (final rows in groups.values) {
      final first = rows.first;
      final hit = first.hit;
      yield Padding(
        padding: const EdgeInsets.only(top: 16, bottom: 4),
        child: Semantics(
          header: true,
          child: Text(
            [
              ?first.spaceName,
              if (first.conversationTitle.isEmpty)
                widget.conversationTitle(hit.conversationId)
              else
                first.conversationTitle,
              if (hit.threadRootId != null)
                first.threadTitle ?? l.threadUntitled,
            ].join(' / '),
            style: Theme.of(context).textTheme.titleSmall,
          ),
        ),
      );
      for (final row in rows) {
        yield _result(context, row);
      }
    }
  }

  Widget _result(BuildContext context, SearchResultRow row) {
    final l = context.l10n;
    final hit = row.hit;
    final snippet = hit.snippet;
    final sender = hit.senderId == widget.myIdentityId
        ? l.chatYou
        : row.senderName == hit.senderId
        ? widget.senderName(hit.senderId)
        : row.senderName;
    final date = DateFormat.yMMMd(
      l.localeName,
    ).add_jm().format(hit.createdAt.toLocal());
    return ListTile(
      key: ValueKey('search-hit:${hit.messageId}'),
      title: Text('$sender · $date'),
      subtitle: Text.rich(
        TextSpan(
          children: [
            TextSpan(text: snippet.text.substring(0, snippet.start)),
            TextSpan(
              text: snippet.text.substring(
                snippet.start,
                snippet.start + snippet.length,
              ),
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
            TextSpan(
              text: snippet.text.substring(snippet.start + snippet.length),
            ),
          ],
        ),
      ),
      onTap: () => _open(hit),
    );
  }

  Future<void> _open(SearchHit hit) async {
    final current = await (widget.database.select(
      widget.database.messages,
    )..where((m) => m.id.equals(hit.messageId))).getSingleOrNull();
    if (!mounted) return;
    if (current != null &&
        !current.deleted &&
        current.conversationId == hit.conversationId) {
      widget.onOpen(hit);
      return;
    }
    final l = context.l10n;
    final open = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l.threadRootUnavailable),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l.commonCancel),
          ),
          if (widget.onOpenContainer != null)
            TextButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(l.commonOpen),
            ),
        ],
      ),
    );
    if (mounted && open == true) widget.onOpenContainer?.call(hit);
  }
}
