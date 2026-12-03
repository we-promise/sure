import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../l10n/app_localizations.dart';

import '../providers/accounts_provider.dart';
import '../services/api_config.dart';
import '../services/widget_bridge_service.dart';
import '../widgets/sure_list_group.dart';
import 'paydays_screen.dart';

/// Lets the user give the iOS home screen widget an API key so it can fetch
/// balances on its own.
class WidgetSettingsScreen extends StatefulWidget {
  const WidgetSettingsScreen({super.key});

  @override
  State<WidgetSettingsScreen> createState() => _WidgetSettingsScreenState();
}

class _WidgetSettingsScreenState extends State<WidgetSettingsScreen> {
  final _bridge = WidgetBridgeService.instance;
  final _controller = TextEditingController();

  bool _loading = true;
  bool _loadFailed = false;
  bool _saving = false;
  bool _removing = false;
  bool _available = false;
  bool _hasWidgetKey = false;
  String? _message;
  bool _messageIsError = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (_loadFailed) {
      setState(() {
        _loadFailed = false;
        _loading = true;
      });
    }
    try {
      final available = await _bridge.isAvailable();
      final key = await _bridge.getWidgetApiKey();
      if (!mounted) return;
      setState(() {
        _available = available;
        _hasWidgetKey = key != null && key.isNotEmpty;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadFailed = true;
      });
    }
  }

  /// Shares the balances the app already has, so the widget isn't left empty.
  Future<void> _shareAppBalances(int epoch) async {
    if (!mounted) return;
    final provider = Provider.of<AccountsProvider>(context, listen: false);
    if (provider.accounts.isEmpty) return;
    await _bridge.syncAccounts(
      provider.accounts,
      fromServer: false,
      netWorth: provider.widgetNetWorth,
      netWorthAt: provider.widgetNetWorthAt,
      sinceEpoch: epoch,
    );
  }

  Future<void> _save() async {
    final key = _controller.text.trim();
    if (key.isEmpty) return;
    // Read before testing the key, so a logout during the test drops the save.
    final epoch = _bridge.epoch;
    setState(() {
      _saving = true;
      _message = null;
    });

    final l10n = AppLocalizations.of(context);
    final test = await _bridge.testApiKey(key);
    String? error = switch (test.failure) {
      null => null,
      WidgetKeyTestFailure.rejected => l10n.widgetSettingsKeyRejected,
      WidgetKeyTestFailure.serverError => l10n.widgetSettingsServerError(test.statusCode ?? 0),
      WidgetKeyTestFailure.unreachable => l10n.widgetSettingsUnreachable,
    };
    if (error == null && !_bridge.canSaveWidgetKey) {
      error = l10n.widgetSettingsSaveFailed;
    } else if (error == null) {
      try {
        if (await _bridge.setWidgetApiKey(key, sinceEpoch: epoch)) {
          // With a key saved the widget fetches fresh data itself; this only
          // fills it if it has nothing yet.
          await _shareAppBalances(epoch);
        } else {
          error = epoch == _bridge.epoch
              ? l10n.widgetSettingsSaveNotShared
              : l10n.widgetSettingsLoggedOutNotSaved;
        }
      } catch (_) {
        error = l10n.widgetSettingsSaveFailed;
      }
    }

    // The key may be stored even if the widget couldn't be updated; show
    // what is actually saved.
    bool? stored;
    try {
      stored = await _bridge.getWidgetApiKey() != null;
    } catch (_) {}

    if (!mounted) return;
    setState(() {
      _saving = false;
      if (stored != null) _hasWidgetKey = stored;
      if (error == null) {
        _hasWidgetKey = true;
        _controller.clear();
        _message = l10n.widgetSettingsSaved;
        _messageIsError = false;
      } else {
        _message = error;
        _messageIsError = true;
      }
    });
  }

  Future<void> _remove() async {
    final l10n = AppLocalizations.of(context);
    final epoch = _bridge.epoch;
    setState(() {
      _removing = true;
      _message = null;
    });
    String? error;
    try {
      if (!await _bridge.setWidgetApiKey(null, sinceEpoch: epoch)) {
        // The key is gone from this device, but the widget may still have it.
        error = epoch == _bridge.epoch
            ? l10n.widgetSettingsRemoveNotShared
            : l10n.widgetSettingsLoggedOutCleared;
      }
    } catch (_) {
      error = l10n.widgetSettingsRemoveFailed;
    }
    if (error != null) {
      if (!mounted) return;
      setState(() {
        _removing = false;
        _message = error;
        _messageIsError = true;
      });
      return;
    }
    // A key change drops the widget's saved balances; refill them. The removal
    // itself already succeeded, so a failure here only affects the message.
    var stillRefreshing = false;
    try {
      await _shareAppBalances(epoch);
      // When logged in with an API key, the widget falls back to that key.
      stillRefreshing = await _bridge.effectiveApiKey() != null;
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _removing = false;
      _hasWidgetKey = false;
      _message = stillRefreshing
          ? l10n.widgetSettingsRemovedLoginKey
          : l10n.widgetSettingsRemovedNoRefresh;
      _messageIsError = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = AppLocalizations.of(context);
    final usingLoginKey = !_hasWidgetKey && ApiConfig.isApiKeyAuth;

    return Scaffold(
      appBar: AppBar(title: Text(l10n.widgetSettingsTitle)),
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
                      Text(
                        l10n.widgetSettingsLoadFailed,
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodyMedium,
                      ),
                      const SizedBox(height: 12),
                      ElevatedButton(onPressed: _load, child: Text(l10n.commonTryAgain)),
                    ],
                  ),
                ),
              )
            : ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  if (!WidgetBridgeService.widgetAllowsServer(ApiConfig.baseUrl))
                    Padding(
                      padding: const EdgeInsets.only(bottom: 16),
                      child: Text(
                        WidgetBridgeService.isValidServerUrl(ApiConfig.baseUrl)
                            ? l10n.widgetSettingsHttpsOnly
                            : l10n.widgetSettingsInvalidUrl,
                        style: theme.textTheme.bodyMedium
                            ?.copyWith(color: theme.colorScheme.error),
                      ),
                    ),
                  if (!_available)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 16),
                      child: Text(
                        l10n.widgetSettingsNoAppGroup,
                        style: theme.textTheme.bodyMedium
                            ?.copyWith(color: theme.colorScheme.error),
                      ),
                    ),
                  SureListGroup(
                    children: [
                      SureListRow(
                        title: l10n.widgetSettingsAutoRefresh,
                        subtitle: _hasWidgetKey
                            ? l10n.widgetSettingsAutoRefreshWidgetKey
                            : usingLoginKey
                                ? l10n.widgetSettingsAutoRefreshLoginKey
                                : l10n.widgetSettingsAutoRefreshOff,
                      ),
                      SureListRow(title: l10n.widgetSettingsServer, subtitle: ApiConfig.baseUrl),
                      if (_hasWidgetKey)
                        SureListRow(
                          title: l10n.widgetSettingsRemoveKey,
                          destructive: true,
                          // Not while a replacement is being tested and saved:
                          // that save would put a key back after the removal.
                          onTap: _saving || _removing ? null : _remove,
                        ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  SureListGroup(
                    children: [
                      SureListRow(
                        title: l10n.widgetSettingsPaydays,
                        subtitle: l10n.widgetSettingsPaydaysSubtitle,
                        showChevron: true,
                        onTap: () => Navigator.push(
                          context,
                          MaterialPageRoute(builder: (_) => const PaydaysScreen()),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 24),
                  Text(
                    l10n.widgetSettingsInstructions,
                    style: theme.textTheme.bodyMedium,
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _controller,
                    obscureText: true,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: InputDecoration(
                      labelText: _hasWidgetKey ? l10n.widgetSettingsReplaceKey : l10n.widgetSettingsKey,
                      border: const OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 12),
                  ElevatedButton(
                    onPressed: _saving || _removing ? null : _save,
                    child: _saving
                        ? const SizedBox(
                            height: 18,
                            width: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Text(l10n.widgetSettingsTestAndSave),
                  ),
                  if (_message != null) ...[
                    const SizedBox(height: 12),
                    Text(
                      _message!,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: _messageIsError ? theme.colorScheme.error : null,
                      ),
                    ),
                  ],
                ],
              ),
      ),
    );
  }
}
