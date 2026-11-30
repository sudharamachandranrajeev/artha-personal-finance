import 'dart:async';

import 'package:brahma_core/brahma_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/providers.dart';
import '../../../app/session.dart';
import '../../../db/database.dart';
import '../domain/ledger.dart';
import '../../../ui/components.dart';
import '../../../ui/theme.dart';
import 'ai_categorise_page.dart';
import 'ai_words.dart';
import 'common.dart';
import 'entry_editor.dart';
import 'import_page.dart';

/// How a journal entry reads in a list: what it was, against what, and the
/// net effect on the user's money (positive in, negative out, null for moves
/// between their own accounts).
({String title, String subtitle, int amount, bool flow}) describeEntry(
  EntryView v,
  Map<String, Account> accounts,
) {
  String name(String id) => accounts[id]?.name ?? '?';
  final label = v.entry.payee.isNotEmpty ? v.entry.payee : (v.entry.memo.isNotEmpty ? v.entry.memo : null);
  final categories = v.postings.where((p) => accounts[p.accountId]?.isCategory ?? false).toList();
  if (categories.isNotEmpty) {
    final net = -categories.fold(0, (s, p) => s + p.value);
    final own = v.postings
        .where((p) => !(accounts[p.accountId]?.isCategory ?? false))
        .map((p) => name(p.accountId))
        .join(', ');
    final cats = categories.map((p) => name(p.accountId)).join(', ');
    return (title: label ?? cats, subtitle: label == null ? own : '$cats · $own', amount: net, flow: true);
  }
  final moved = v.postings.where((p) => p.value > 0).fold(0, (s, p) => s + p.value);
  final from = v.postings.where((p) => p.value < 0).map((p) => name(p.accountId)).join(', ');
  final to = v.postings.where((p) => p.value > 0).map((p) => name(p.accountId)).join(', ');
  return (title: label ?? 'Transfer', subtitle: '$from → $to', amount: moved, flow: false);
}

class TransactionsPage extends ConsumerStatefulWidget {
  const TransactionsPage({super.key, this.review = false});

  /// Open on the review queue.
  final bool review;

  @override
  ConsumerState<TransactionsPage> createState() => _TransactionsPageState();
}

class _TransactionsPageState extends ConsumerState<TransactionsPage> {
  final _search = TextEditingController();
  Timer? _debounce;
  String _query = '';
  String? _account;

  /// Showing only the entries that wait for review.
  late bool _review = widget.review;
  final _selected = <String>{};

  /// Keyboard position in the review list.
  int _cursor = 0;
  List<EntryView> _rows = const [];
  final _keys = <String, GlobalKey>{};
  final _focus = FocusNode(debugLabel: 'review');
  final _searchFocus = FocusNode(debugLabel: 'search');

  /// Rows swiped away, hidden until the list reloads without them.
  final _gone = <String>{};

  /// The last change made here, for Ctrl+Z.
  Future<void> Function(AppSession s)? _undo;
  List<Account> _accounts = const [];

  @override
  void initState() {
    super.initState();
    // The keyboard cursor only shows while the list has focus.
    _focus.addListener(() => setState(() {}));
    _searchFocus.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _search.dispose();
    _focus.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _setReview(bool on) => setState(() {
    _review = on;
    _selected.clear();
    _cursor = 0;
    if (on) _focus.requestFocus();
  });

  /// Offers Undo for a change, on screen and with Ctrl+Z.
  void _offerUndo(String message, Future<void> Function(AppSession s) undo) {
    Future<void> once(AppSession s) async {
      _undo = null;
      await undo(s);
    }

    _undo = once;
    showUndo(context, message, once);
  }

  Future<void> _undoLast() async {
    final undo = _undo;
    if (undo == null) return;
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    _undo = null;
    if (await guarded(context, () => ref.mutate(undo)) && mounted) showMessage(context, 'Undone');
  }

  Future<bool> _markReviewed(Iterable<String> ids) async {
    final list = ids.toList();
    if (list.isEmpty) return false;
    final ok = await guarded(context, () => ref.mutate((s) => s.ledger.setReviewed(list)));
    if (!ok || !mounted) return false;
    setState(() => _selected.removeAll(list));
    _offerUndo('Marked ${list.length} reviewed', (s) => s.ledger.setReviewed(list, reviewed: false));
    return true;
  }

  /// The entries a key or bar action applies to: the ticked ones, else the
  /// one under the cursor.
  List<String> get _targets => _selected.isNotEmpty
      ? _selected.toList()
      : [if (_rows.isNotEmpty) _rows[_cursor.clamp(0, _rows.length - 1)].entry.id];

  Future<void> _setCategory(List<Account> accounts, List<String> ids) async {
    if (ids.isEmpty) return;
    final before = [
      for (final v in _rows)
        if (ids.contains(v.entry.id)) (v.entry, v.postings),
    ];
    final categories = accounts.where((a) => a.isCategory && !a.closed && a.id != uncategorizedId).toList()
      ..sort((a, b) => a.kind == b.kind ? a.name.compareTo(b.name) : a.kind.compareTo(b.kind));
    final picked = await showDialog<String>(
      context: context,
      builder: (context) => SimpleDialog(
        title: Text('File ${ids.length} under'),
        children: [
          for (final c in categories)
            SimpleDialogOption(onPressed: () => Navigator.pop(context, c.id), child: Text(c.name)),
        ],
      ),
    );
    if (picked == null || !mounted) return;
    var changed = 0;
    final ok = await guarded(
      context,
      () async => changed = await ref.mutate((s) => s.ledger.recategorise(ids, picked)),
    );
    if (!ok || !mounted) return;
    setState(() => _selected.removeAll(ids));
    final left = ids.length - changed;
    final message = left == 0
        ? 'Filed $changed ${changed == 1 ? 'entry' : 'entries'}'
        : 'Filed $changed; $left left alone (transfers and splits change in the editor)';
    if (changed == 0) return showMessage(context, message);
    _offerUndo(message, (s) => s.ledger.restoreEntries(before));
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent e) {
    // Typing in the search box is text, not commands.
    if (_searchFocus.hasFocus) return KeyEventResult.ignored;
    if (e is KeyDownEvent &&
        e.logicalKey == LogicalKeyboardKey.keyZ &&
        (HardwareKeyboard.instance.isControlPressed || HardwareKeyboard.instance.isMetaPressed)) {
      _undoLast();
      return KeyEventResult.handled;
    }
    if (!_review || _rows.isEmpty || e is KeyUpEvent) return KeyEventResult.ignored;
    final at = _cursor.clamp(0, _rows.length - 1);
    final current = _rows[at].entry.id;
    switch (e.logicalKey) {
      case LogicalKeyboardKey.arrowDown || LogicalKeyboardKey.arrowUp:
        final next = (at + (e.logicalKey == LogicalKeyboardKey.arrowDown ? 1 : -1)).clamp(
          0,
          _rows.length - 1,
        );
        setState(() => _cursor = next);
        final box = _keys[_rows[next].entry.id]?.currentContext;
        if (box != null) {
          Scrollable.ensureVisible(box, alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd);
        }
      case LogicalKeyboardKey.keyR when e is KeyDownEvent:
        // The list shrinks, so the cursor lands on the next one.
        _markReviewed([current]);
      case LogicalKeyboardKey.space when e is KeyDownEvent:
        setState(() => _selected.contains(current) ? _selected.remove(current) : _selected.add(current));
      case LogicalKeyboardKey.keyC when e is KeyDownEvent:
        _setCategory(_accounts, _targets);
      case LogicalKeyboardKey.enter when e is KeyDownEvent:
        openEntryEditor(context, existing: _rows[at]);
      default:
        return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final list = ref.watch(accountsProvider).value ?? const <Account>[];
    _accounts = list;
    final accounts = {for (final a in list) a.id: a};
    final entries = ref.watch(entriesProvider((query: _query, accountId: _account, review: _review)));
    final toReview = ref.watch(reviewCountProvider).value ?? 0;
    return PageScaffold(
      title: 'Transactions',
      actions: [
        HintIconButton(
          'tx.words',
          icon: Icons.auto_awesome_outlined,
          label: 'Add from words',
          onPressed: () => addFromWords(context, ref),
        ),
        HintIconButton(
          'nav.import',
          icon: Icons.upload_file,
          label: 'Import statement',
          onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const ImportPage())),
        ),
      ],
      fab: Hint(
        'tx.add',
        child: FloatingActionButton.extended(
          onPressed: () => openEntryEditor(context, accountId: _account),
          icon: const Icon(Icons.add),
          label: const Text('Transaction'),
        ),
      ),
      body: _body(
        entries,
        list,
        accounts,
        filters: Wrap(
          spacing: 12,
          runSpacing: 12,
          children: [
            SizedBox(
              width: 360,
              child: Hint(
                'tx.search',
                child: TextField(
                  controller: _search,
                  focusNode: _searchFocus,
                  decoration: InputDecoration(
                    prefixIcon: const Icon(Icons.search),
                    hintText: 'Search',
                    suffixIcon: _query.isEmpty
                        ? null
                        : IconButton(
                            tooltip: 'Clear',
                            icon: const Icon(Icons.close),
                            onPressed: () => setState(() {
                              _search.clear();
                              _query = '';
                            }),
                          ),
                  ),
                  onChanged: (v) {
                    _debounce?.cancel();
                    _debounce = Timer(const Duration(milliseconds: 300), () => setState(() => _query = v));
                  },
                ),
              ),
            ),
            SizedBox(
              width: 280,
              child: DropdownButtonFormField<String?>(
                initialValue: _account,
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'Account'),
                items: [
                  const DropdownMenuItem(value: null, child: Text('All accounts')),
                  for (final a in list.where((a) => a.isReal))
                    DropdownMenuItem(
                      value: a.id,
                      child: Text(a.name, overflow: TextOverflow.ellipsis),
                    ),
                ],
                onChanged: (v) => setState(() => _account = v),
              ),
            ),
            if (toReview > 0 || _review)
              Hint(
                'tx.review',
                child: FilterChip(
                  avatar: const Icon(Icons.fact_check_outlined, size: 18),
                  label: Text('To review ($toReview)'),
                  selected: _review,
                  onSelected: _setReview,
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// The page as a lazily built list: one item per day, made only when it
  /// scrolls into view, so 500 entries cost what a screenful does.
  Widget _body(
    AsyncValue<List<EntryView>> entries,
    List<Account> list,
    Map<String, Account> accounts, {
    required Widget filters,
  }) {
    Widget box(Widget child) => SliverToBoxAdapter(child: Readable(child: child));
    final fresh = entries.value;
    final content = fresh == null
        ? [
            box(
              AsyncView(
                entries,
                onRetry: () => ref.invalidate(entriesProvider),
                builder: (_) => const SizedBox.shrink(),
              ),
            ),
          ]
        : _rowSlivers(fresh, list, accounts, box);
    return Focus(
      focusNode: _focus,
      autofocus: _review,
      onKeyEvent: _onKey,
      child: CustomScrollView(
        slivers: [
          SliverPadding(
            // Room for the FAB and whatever floats over the bottom.
            padding: EdgeInsets.fromLTRB(16, 8, 16, 96 + MediaQuery.paddingOf(context).bottom),
            sliver: SliverMainAxisGroup(
              slivers: [
                box(const HintBanner('page.transactions')),
                box(filters),
                box(const SizedBox(height: 16)),
                ...content,
              ],
            ),
          ),
        ],
      ),
    );
  }

  List<Widget> _rowSlivers(
    List<EntryView> fresh,
    List<Account> list,
    Map<String, Account> accounts,
    Widget Function(Widget) box,
  ) {
    // A swiped row stays hidden until the reload drops it; if it comes back
    // (undo), it shows again.
    _gone.retainAll({for (final v in fresh) v.entry.id});
    final rows = _gone.isEmpty ? fresh : [...fresh.where((v) => !_gone.contains(v.entry.id))];
    _rows = rows;
    if (rows.isEmpty && _review) {
      return [
        box(
          EmptyState(
            icon: Icons.task_alt,
            title: 'All reviewed',
            message: 'New imports land here until you have looked at them.',
            actions: [OutlinedButton(onPressed: () => _setReview(false), child: const Text('Show all'))],
          ),
        ),
      ];
    }
    if (rows.isEmpty) {
      return [
        box(
          EmptyState(
            icon: Icons.receipt_long_outlined,
            title: _query.isEmpty ? 'No transactions yet' : 'Nothing matches "$_query"',
            message: _query.isEmpty ? 'Record one with the button below, or import a bank statement.' : null,
          ),
        ),
      ];
    }
    final skin = ArthaSkin.of(context);
    final ids = {for (final v in rows) v.entry.id};
    _selected.retainAll(ids);
    _keys.removeWhere((id, _) => !ids.contains(id));
    final index = {for (final (i, v) in rows.indexed) v.entry.id: i};
    final days = groupByDate(rows, (v) => v.entry.date);
    return [
      if (_review) box(_reviewBar(rows, list)),
      SliverList.builder(
        itemCount: days.length,
        itemBuilder: (context, i) {
          final (date, day) = days[i];
          return Readable(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(4, 12, 4, 8),
                  child: Text(
                    niceDate(date),
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: skin.muted),
                  ),
                ),
                Card(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [for (final v in day) _txRow(v, accounts, index[v.entry.id]!)],
                  ),
                ),
              ],
            ),
          );
        },
      ),
      if (rows.length >= 500)
        box(
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(
              'Showing the latest 500. Search or pick an account to narrow it down.',
              style: TextStyle(color: skin.muted),
            ),
          ),
        ),
    ];
  }

  Widget _reviewBar(List<EntryView> rows, List<Account> accounts) {
    final all = _selected.length == rows.length;
    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          children: [
            Checkbox(
              tristate: true,
              value: _selected.isEmpty ? false : (all ? true : null),
              onChanged: (_) => setState(() {
                if (all) {
                  _selected.clear();
                } else {
                  _selected.addAll(rows.map((v) => v.entry.id));
                }
              }),
            ),
            Text(_selected.isEmpty ? 'Select entries' : '${_selected.length} selected'),
            FilledButton.tonalIcon(
              onPressed: _selected.isEmpty ? null : () => _setCategory(accounts, _selected.toList()),
              icon: const Icon(Icons.category_outlined),
              label: const Text('Set category'),
            ),
            OutlinedButton.icon(
              onPressed: () => openAiCategorise(context, ref),
              icon: const Icon(Icons.auto_awesome_outlined),
              label: const Text('Suggest with AI'),
            ),
            FilledButton.icon(
              onPressed: () =>
                  _markReviewed(_selected.isEmpty ? rows.map((v) => v.entry.id) : [..._selected]),
              icon: const Icon(Icons.done_all),
              label: Text(_selected.isEmpty ? 'Mark all reviewed' : 'Mark reviewed'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _txRow(EntryView v, Map<String, Account> accounts, int index) {
    final d = describeEntry(v, accounts);
    final id = v.entry.id;
    final row = TxRow(
      leading: _review
          ? Checkbox(
              value: _selected.contains(id),
              onChanged: (on) => setState(() => on == true ? _selected.add(id) : _selected.remove(id)),
            )
          : null,
      title: d.title,
      subtitle: d.subtitle,
      trailing: d.flow
          ? Amount(
              d.amount,
              v.entry.currency,
              signed: true,
              flow: true,
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
            )
          : Text(
              money(d.amount, v.entry.currency),
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700).merge(tabular),
            ),
      caption: d.flow ? (d.amount > 0 ? 'Income' : 'Spending') : 'Transfer',
      onTap: () => openEntryEditor(context, existing: v),
    );
    if (!_review) return row;
    final scheme = Theme.of(context).colorScheme;
    Widget swipeLabel(IconData icon, String text, Color color, Alignment align) => Container(
      alignment: align,
      padding: const EdgeInsets.symmetric(horizontal: 20),
      decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(16)),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [Icon(icon, size: 20), const SizedBox(width: 8), Text(text)],
      ),
    );
    // Swipe right: reviewed. Swipe left: choose a category.
    return Dismissible(
      key: ValueKey('swipe-$id'),
      background: swipeLabel(Icons.done, 'Reviewed', scheme.primaryContainer, Alignment.centerLeft),
      secondaryBackground: swipeLabel(
        Icons.category_outlined,
        'Category',
        scheme.secondaryContainer,
        Alignment.centerRight,
      ),
      confirmDismiss: (direction) async {
        if (direction == DismissDirection.startToEnd) return _markReviewed([id]);
        await _setCategory(_accounts, [id]);
        return false;
      },
      onDismissed: (_) => setState(() => _gone.add(id)),
      child: Container(
        key: _keys.putIfAbsent(id, GlobalKey.new),
        decoration: BoxDecoration(
          color: index == _cursor.clamp(0, _rows.length - 1) && _focus.hasFocus && !_searchFocus.hasFocus
              ? scheme.primary.withValues(alpha: 0.08)
              : null,
          borderRadius: BorderRadius.circular(16),
        ),
        child: row,
      ),
    );
  }
}
