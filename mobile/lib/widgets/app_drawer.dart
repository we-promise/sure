import 'package:flutter/material.dart';

import '../l10n/app_localizations.dart';
import '../theme/sure_colors.dart';
import '../theme/sure_spacing.dart';
import '../theme/sure_tokens.dart';
import '../theme/sure_typography.dart';

/// A single destination rendered in the [AppDrawer].
///
/// A destination is one of two kinds:
///  * A *primary* destination carries an [index] — the position of its screen
///    inside the shell's `IndexedStack`. Selecting it switches the active
///    screen and the row shows a selected state when it matches.
///  * A *link* destination carries an [onTap] instead — selecting it pushes a
///    route. These are secondary features that stay lazy rather than living in
///    the always-built `IndexedStack`, and they never show a selected state.
class AppDrawerDestination {
  const AppDrawerDestination({
    required this.icon,
    required this.selectedIcon,
    required this.label,
    this.index,
    this.onTap,
    this.actions,
  }) : assert(
          index != null || onTap != null,
          'A drawer destination needs either an index or an onTap.',
        );

  final IconData icon;
  final IconData selectedIcon;
  final String label;
  final int? index;
  final VoidCallback? onTap;

  /// App-bar actions the shell renders while this destination is active. The
  /// drawer itself ignores them; they belong to the single persistent app bar.
  final List<Widget>? actions;
}

/// Permanent mobile navigation drawer for the app shell.
///
/// The drawer owns presentation only: it renders a profile header and the list
/// of destinations, highlights the active one, closes itself on selection, and
/// delegates the actual navigation to [onSelect]. It does not fetch data or
/// decide which destinations exist — the shell passes those in.
class AppDrawer extends StatelessWidget {
  const AppDrawer({
    super.key,
    required this.destinations,
    required this.selectedIndex,
    required this.onSelect,
    this.userName,
  });

  final List<AppDrawerDestination> destinations;
  final int selectedIndex;
  final ValueChanged<int> onSelect;
  final String? userName;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final palette = SureColors.of(context).palette;

    final trimmedName = userName?.trim() ?? '';
    final displayName =
        trimmedName.isEmpty ? l.drawerAccountFallbackName : trimmedName;
    // First user-perceived character, so a name starting with an emoji or
    // other surrogate-pair/combining sequence isn't cut in half.
    final initial =
        trimmedName.isEmpty ? 'U' : trimmedName.characters.first.toUpperCase();

    return Drawer(
      backgroundColor: palette.container,
      child: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _ProfileHeader(displayName: displayName, initial: initial),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                SureSpacing.xl,
                SureSpacing.md,
                SureSpacing.xl,
                SureSpacing.sm,
              ),
              child: Text(
                l.drawerMenuSection.toUpperCase(),
                style: TextStyle(
                  fontSize: SureTypography.xs,
                  fontWeight: SureTokens.weightSemibold,
                  letterSpacing: 0.8,
                  color: palette.textSubdued,
                ),
              ),
            ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.symmetric(
                  horizontal: SureSpacing.sm,
                ),
                children: [
                  for (final destination in destinations)
                    _DrawerItem(
                      destination: destination,
                      selected: destination.index != null &&
                          destination.index == selectedIndex,
                      onTap: () {
                        // Close the drawer before navigating so the selected
                        // screen animates in cleanly and system back returns to
                        // the shell, not a half-open drawer.
                        Navigator.of(context).pop();
                        final index = destination.index;
                        if (index != null) {
                          onSelect(index);
                        } else {
                          destination.onTap?.call();
                        }
                      },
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

class _ProfileHeader extends StatelessWidget {
  const _ProfileHeader({required this.displayName, required this.initial});

  final String displayName;
  final String initial;

  @override
  Widget build(BuildContext context) {
    final palette = SureColors.of(context).palette;
    return Padding(
      padding: const EdgeInsets.all(SureSpacing.xl),
      child: Row(
        children: [
          CircleAvatar(
            radius: 24,
            backgroundColor: palette.bgInverse,
            child: Text(
              initial,
              style: TextStyle(
                fontSize: SureTypography.lg,
                fontWeight: SureTokens.weightSemibold,
                color: palette.textInverse,
              ),
            ),
          ),
          const SizedBox(width: SureSpacing.md),
          Expanded(
            child: Text(
              displayName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: SureTypography.base,
                fontWeight: SureTokens.weightSemibold,
                color: palette.textPrimary,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _DrawerItem extends StatelessWidget {
  const _DrawerItem({
    required this.destination,
    required this.selected,
    required this.onTap,
  });

  final AppDrawerDestination destination;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = SureColors.of(context).palette;
    final foreground = selected ? palette.textPrimary : palette.textSecondary;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Material(
        color: selected ? palette.surfaceInset : Colors.transparent,
        borderRadius: BorderRadius.circular(SureTokens.radiusMd),
        child: InkWell(
          borderRadius: BorderRadius.circular(SureTokens.radiusMd),
          onTap: onTap,
          child: Semantics(
            selected: selected,
            button: true,
            child: Container(
              // 44pt minimum touch target per the accessibility guidance.
              constraints: const BoxConstraints(minHeight: 48),
              padding: const EdgeInsets.symmetric(
                horizontal: SureSpacing.md,
                vertical: SureSpacing.sm,
              ),
              child: Row(
                children: [
                  Icon(
                    selected ? destination.selectedIcon : destination.icon,
                    color: foreground,
                    size: 22,
                  ),
                  const SizedBox(width: SureSpacing.md),
                  Expanded(
                    child: Text(
                      destination.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: SureTypography.base,
                        fontWeight: selected
                            ? SureTokens.weightSemibold
                            : SureTokens.weightMedium,
                        color: foreground,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
