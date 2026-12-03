import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';

import '../l10n/app_localizations.dart';
import '../models/account.dart';
import '../models/pay_schedule.dart';
import '../providers/accounts_provider.dart';
import '../services/widget_bridge_service.dart';
import '../widgets/sure_list_group.dart';

/// Payday schedules per bank account, for the home screen widget's payday
/// countdown.
class PaydaysScreen extends StatefulWidget {
  const PaydaysScreen({super.key});

  @override
  State<PaydaysScreen> createState() => _PaydaysScreenState();
}

class _PaydaysScreenState extends State<PaydaysScreen> {
  final _bridge = WidgetBridgeService.instance;
  Map<String, PaySchedule> _schedules = {};
  bool _loading = true;
  bool _loadFailed = false;
  // Saves run one after another, each starting from the previous result, so
  // quick edits to different accounts can't overwrite each other.
  Future<void> _saving = Future.value();

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (_loadFailed) {
      setState(() {
        _loading = true;
        _loadFailed = false;
      });
    }
    final schedules = await _bridge.getPaydays();
    if (!mounted) return;
    setState(() {
      _loading = false;
      // On a failed read, nothing can be edited, so saved schedules aren't
      // replaced by an empty set.
      _loadFailed = schedules == null;
      _schedules = schedules ?? {};
    });
  }

  /// Saves one account's schedule (null removes it). Returns whether it was written.
  Future<bool> _save(String accountId, PaySchedule? schedule) {
    final result = _saving.then((_) async {
      final updated = Map<String, PaySchedule>.of(_schedules);
      if (schedule == null) {
        updated.remove(accountId);
      } else {
        updated[accountId] = schedule;
      }
      final ok = await _bridge.setPaydays(updated);
      if (ok) {
        _schedules = updated;
        if (mounted) setState(() {});
      }
      return ok;
    });
    _saving = result.then((_) {}, onError: (Object _) {});
    return result;
  }

  String _summary(AppLocalizations l, PaySchedule? schedule) {
    if (schedule == null) return l.paydaysNotSet;
    final days = schedule.daysUntilPayday(DateTime.now());
    final frequency = frequencyLabel(l, schedule.frequency);
    return days == null ? frequency : '$frequency · ${l.paydaysCountdown(days)}';
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final accounts = context
        .watch<AccountsProvider>()
        .accounts
        .where((a) => a.accountType == 'depository' && (a.status == null || a.status == 'active'))
        .toList()
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));

    return Scaffold(
      appBar: AppBar(title: Text(l.paydaysTitle)),
      body: SafeArea(
        child: _loading
            ? const Center(child: CircularProgressIndicator())
            : _loadFailed
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(l.paydaysLoadFailed,
                          textAlign: TextAlign.center, style: theme.textTheme.bodyMedium),
                      const SizedBox(height: 12),
                      ElevatedButton(onPressed: _load, child: Text(l.commonTryAgain)),
                    ],
                  ),
                ),
              )
            : ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  if (accounts.isEmpty)
                    Text(l.paydaysNoAccounts, style: theme.textTheme.bodyMedium)
                  else
                    SureListGroup(
                      children: [
                        for (final account in accounts)
                          SureListRow(
                            title: account.name,
                            subtitle: _summary(l, _schedules[account.id]),
                            showChevron: true,
                            onTap: () => Navigator.push(
                              context,
                              MaterialPageRoute(
                                builder: (_) => _PaydayEditor(
                                  account: account,
                                  initial: _schedules[account.id],
                                  onSave: (schedule) => _save(account.id, schedule),
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  const SizedBox(height: 16),
                  Text(l.paydaysHowToShow, style: theme.textTheme.bodySmall),
                ],
              ),
      ),
    );
  }
}

String frequencyLabel(AppLocalizations l, PayFrequency frequency) => switch (frequency) {
      PayFrequency.weekly => l.paydaysWeekly,
      PayFrequency.biweekly => l.paydaysBiweekly,
      PayFrequency.semimonthly => l.paydaysSemimonthly,
      PayFrequency.monthly => l.paydaysMonthly,
    };

/// One account's schedule. Every change is saved right away.
class _PaydayEditor extends StatefulWidget {
  const _PaydayEditor({required this.account, required this.initial, required this.onSave});

  final Account account;
  final PaySchedule? initial;
  final Future<bool> Function(PaySchedule? schedule) onSave;

  @override
  State<_PaydayEditor> createState() => _PaydayEditorState();
}

class _PaydayEditorState extends State<_PaydayEditor> {
  late bool _enabled = widget.initial != null;
  late PaySchedule _draft = widget.initial ?? PaySchedule.starting(DateTime.now());
  bool _saveFailed = false;

  Future<void> _apply({bool? enabled, PaySchedule? draft}) async {
    // Also reached after the date picker closes, when this screen may be gone.
    if (!mounted) return;
    setState(() {
      _enabled = enabled ?? _enabled;
      _draft = draft ?? _draft;
    });
    final ok = await widget.onSave(_enabled ? _draft : null);
    if (mounted) setState(() => _saveFailed = !ok);
  }

  Future<void> _pickAnchor() async {
    final current = PaySchedule.parseIsoDay(_draft.anchorDay) ?? DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: DateTime(current.year, current.month, current.day),
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
    );
    if (picked != null) await _apply(draft: _draft.copyWith(anchorDay: PaySchedule.isoDay(picked)));
  }

  static String _formatDay(String isoDay, String locale) {
    final day = PaySchedule.parseIsoDay(isoDay);
    return day == null ? isoDay : DateFormat.yMMMd(locale).format(day);
  }

  Widget _dayPicker(AppLocalizations l, String label, int value, ValueChanged<int> onChanged) {
    return ListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(label),
      trailing: DropdownButton<int>(
        value: value.clamp(1, PaySchedule.lastDay),
        items: [
          for (var day = 1; day <= 30; day++) DropdownMenuItem(value: day, child: Text('$day')),
          DropdownMenuItem(value: PaySchedule.lastDay, child: Text(l.paydaysLastDay)),
        ],
        onChanged: (v) => v == null ? null : onChanged(v),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final locale = Localizations.localeOf(context).toString();
    final next = _draft.nextPayday(DateTime.now());
    final days = _draft.daysUntilPayday(DateTime.now());
    final monthly = _draft.frequency == PayFrequency.monthly || _draft.frequency == PayFrequency.semimonthly;

    return Scaffold(
      appBar: AppBar(title: Text(widget.account.name)),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(l.paydaysGetsPaid),
              value: _enabled,
              onChanged: (v) => _apply(enabled: v),
            ),
            if (_saveFailed)
              Text(l.paydaysSaveFailed,
                  style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.error)),
            if (_enabled) ...[
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(l.paydaysHowOften),
                trailing: DropdownButton<PayFrequency>(
                  value: _draft.frequency,
                  items: [
                    for (final f in PayFrequency.values)
                      DropdownMenuItem(value: f, child: Text(frequencyLabel(l, f))),
                  ],
                  onChanged: (f) => f == null ? null : _apply(draft: _draft.copyWith(frequency: f)),
                ),
              ),
              if (!monthly) ...[
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(l.paydaysAnyPayday),
                  subtitle: Text(l.paydaysAnchorHint),
                  trailing: TextButton(
                    onPressed: _pickAnchor,
                    child: Text(_formatDay(_draft.anchorDay, locale)),
                  ),
                ),
              ],
              if (_draft.frequency == PayFrequency.monthly)
                _dayPicker(l, l.paydaysPayday, _draft.firstDay,
                    (v) => _apply(draft: _draft.copyWith(firstDay: v))),
              if (_draft.frequency == PayFrequency.semimonthly) ...[
                _dayPicker(l, l.paydaysFirstPayday, _draft.firstDay,
                    (v) => _apply(draft: _draft.copyWith(firstDay: v))),
                _dayPicker(l, l.paydaysSecondPayday, _draft.secondDay,
                    (v) => _apply(draft: _draft.copyWith(secondDay: v))),
              ],
              if (monthly)
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(l.paydaysWeekendFriday),
                  value: _draft.weekendToFriday,
                  onChanged: (v) => _apply(draft: _draft.copyWith(weekendToFriday: v)),
                ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(l.paydaysArrival(_draft.daysEarly)),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      icon: const Icon(Icons.remove),
                      onPressed: _draft.daysEarly > 0
                          ? () => _apply(draft: _draft.copyWith(daysEarly: _draft.daysEarly - 1))
                          : null,
                    ),
                    IconButton(
                      icon: const Icon(Icons.add),
                      onPressed: _draft.daysEarly < 3
                          ? () => _apply(draft: _draft.copyWith(daysEarly: _draft.daysEarly + 1))
                          : null,
                    ),
                  ],
                ),
              ),
              if (next != null && days != null) ...[
                const Divider(height: 32),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(l.paydaysNextPayday),
                  subtitle: Text(l.paydaysCountdown(days)),
                  trailing: Text(DateFormat.MMMEd(locale).format(next)),
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}
