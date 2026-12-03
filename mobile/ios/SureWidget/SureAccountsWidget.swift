import AppIntents
import SwiftUI
import WidgetKit

// MARK: - Timeline

struct AccountsEntry: TimelineEntry {
    let date: Date
    let snapshot: SureWidgetSnapshot?
    let isLive: Bool
    let needsSetup: Bool
    /// The app's privacy mode: balances and net worth are masked.
    let hideBalances: Bool
    let configuration: AccountsWidgetIntent
    /// Payday schedules per account, set in the app.
    var paydays: [String: PaySchedule] = PaydayStore.load()

    static func placeholder(_ configuration: AccountsWidgetIntent = AccountsWidgetIntent()) -> AccountsEntry {
        AccountsEntry(
            date: Date(),
            snapshot: SureWidgetSnapshot(updatedAt: Date(), accounts: [
                SureWidgetAccount(id: "1", name: String(localized: "Checking"), balance: "$2,450.12",
                                  balanceCents: 245012, currency: "USD", classification: "asset",
                                  accountType: "depository", institutionName: String(localized: "Credit Union")),
                SureWidgetAccount(id: "2", name: String(localized: "Savings"), balance: "$8,100.00",
                                  balanceCents: 810000, currency: "USD", classification: "asset",
                                  accountType: "depository", institutionName: String(localized: "Credit Union")),
                SureWidgetAccount(id: "3", name: String(localized: "Retirement"), balance: "$15,320.44",
                                  balanceCents: 1532044, currency: "USD", classification: "asset",
                                  accountType: "investment", institutionName: String(localized: "Brokerage")),
            ]),
            isLive: true,
            needsSetup: false,
            hideBalances: false,
            configuration: configuration
        )
    }
}

struct AccountsProvider: AppIntentTimelineProvider {
    /// A snapshot newer than this is reused instead of fetching again (e.g. right
    /// after the refresh button already fetched).
    private let reuseWindow: TimeInterval = 60

    func placeholder(in context: Context) -> AccountsEntry { .placeholder() }

    func snapshot(for configuration: AccountsWidgetIntent, in context: Context) async -> AccountsEntry {
        if context.isPreview, SureWidgetStore.loadSnapshot() == nil {
            return .placeholder(configuration)
        }
        return await makeEntry(configuration)
    }

    func timeline(for configuration: AccountsWidgetIntent, in context: Context) async -> Timeline<AccountsEntry> {
        let entry = await makeEntry(configuration)
        // iOS treats this as a request; it may refresh less often on low battery
        // or when the widget is rarely seen.
        let next = Date().addingTimeInterval(15 * 60)
        // A second entry at midnight keeps the payday countdown right even if
        // iOS skips the next refresh.
        var entries = [entry]
        if let midnight = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: Date())) {
            entries.append(AccountsEntry(date: midnight, snapshot: entry.snapshot, isLive: entry.isLive,
                                         needsSetup: entry.needsSetup, hideBalances: entry.hideBalances,
                                         configuration: configuration, paydays: entry.paydays))
        }
        return Timeline(entries: entries, policy: .after(next))
    }

    private func makeEntry(_ configuration: AccountsWidgetIntent) async -> AccountsEntry {
        let config = SureWidgetStore.loadConfig()
        // Fail closed like the app: mask unless the app said not to.
        let hideBalances = config?.hideBalances ?? true
        // Reuse only data fetched from the server just now, not the app's cache,
        // and not after a fetch failed since (e.g. the refresh button found the
        // server offline or the key revoked): fetch again so that shows.
        if let saved = SureWidgetStore.loadSnapshot(), saved.cached != true,
           Date().timeIntervalSince(saved.updatedAt) < reuseWindow,
           !SureWidgetStore.refreshFailed(since: saved.updatedAt) {
            // Fresh data from the app or a refresh just now. Without a key the
            // widget can't refresh it itself, so show that.
            let hasKey = config?.apiKey?.isEmpty == false
            return AccountsEntry(date: Date(), snapshot: saved, isLive: hasKey, needsSetup: !hasKey,
                                 hideBalances: hideBalances, configuration: configuration)
        }
        let result = await SureWidgetAPI.refreshSnapshot()
        // Privacy mode may have been turned on while this was fetching.
        let hideNow = SureWidgetStore.loadConfig()?.hideBalances ?? true
        return AccountsEntry(date: Date(), snapshot: result.snapshot, isLive: result.isLive,
                             needsSetup: result.needsSetup, hideBalances: hideNow,
                             configuration: configuration)
    }
}

// MARK: - Helpers

extension AccountsEntry {
    var accounts: [SureWidgetAccount] {
        let all = snapshot?.accounts ?? []
        // Accounts picked under "Edit Widget": show exactly those, in the picked order.
        if let picked = configuration.accounts, !picked.isEmpty {
            let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return picked.compactMap { byID[$0.id] }
        }
        let visible = configuration.showLiabilities ? all : all.filter { !$0.isLiability }
        // Assets first, then liabilities; largest balances first within each.
        return visible.sorted { a, b in
            if a.isLiability != b.isLiability { return !a.isLiability }
            return abs(a.balanceCents ?? 0) > abs(b.balanceCents ?? 0)
        }
    }

    /// When the balances were last updated, unless that isn't known.
    var updatedTime: Date? {
        snapshot?.timeUnknown == true ? nil : snapshot?.updatedAt
    }

    /// Net worth as computed by the server (in the family's currency), if loaded.
    var netWorth: String? {
        guard configuration.showNetWorth, let netWorth = snapshot?.netWorth else { return nil }
        return hideBalances ? AccountsEntry.masked : netWorth
    }

    func balance(of account: SureWidgetAccount) -> String {
        hideBalances ? AccountsEntry.masked : account.balance
    }

    /// Days until payday for an account picked under Payday Countdown that has
    /// a schedule, counted from this entry's date.
    func daysUntilPayday(_ id: String) -> Int? {
        guard configuration.countdownAccounts?.contains(where: { $0.id == id }) == true else { return nil }
        return paydays[id]?.daysUntilPayday(from: date)
    }

    /// "Payday in 3 days" (short: "Pay in 3d"), or nil without a countdown.
    func countdown(for account: SureWidgetAccount, short: Bool) -> (text: String, soon: Bool)? {
        guard let days = daysUntilPayday(account.id) else { return nil }
        return (PaySchedule.countdownText(days: days, short: short), days <= 1)
    }

    static let masked = "••••"
}

// MARK: - Views

struct AccountsWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: AccountsEntry

    var body: some View {
        Group {
            if entry.snapshot == nil {
                EmptyStateView(needsSetup: entry.needsSetup, compact: family == .accessoryRectangular)
            } else {
                switch family {
                case .accessoryRectangular: LockScreenView(entry: entry)
                case .systemSmall: ListLayout(entry: entry, maxRows: 3, compact: true)
                case .systemMedium: ListLayout(entry: entry, maxRows: 4, compact: false)
                default: ListLayout(entry: entry, maxRows: 12, compact: false)
                }
            }
        }
        .containerBackground(.fill.tertiary, for: .widget)
    }
}

private struct ListLayout: View {
    let entry: AccountsEntry
    let maxRows: Int
    let compact: Bool

    var body: some View {
        let accounts = entry.accounts
        let most = min(maxRows, accounts.count)
        // Uses the largest row count that fits (large text sizes fit fewer), so
        // "+N more" counts every account that isn't shown.
        ViewThatFits(in: .vertical) {
            ForEach(Array((0...most).reversed()), id: \.self) { count in
                content(shown: Array(accounts.prefix(count)), hidden: accounts.count - count)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
    }

    private func content(shown: [SureWidgetAccount], hidden: Int) -> some View {
        VStack(alignment: .leading, spacing: compact ? 4 : 6) {
            Header(entry: entry, compact: compact)

            VStack(alignment: .leading, spacing: compact ? 4 : 5) {
                ForEach(shown) { account in
                    AccountRow(account: account, balance: entry.balance(of: account),
                               countdown: entry.countdown(for: account, short: compact), compact: compact)
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)

            Spacer(minLength: 0)

            HStack(spacing: 4) {
                if hidden > 0 {
                    Text("+\(hidden) more")
                }
                Spacer(minLength: 0)
                if entry.needsSetup {
                    // No API key: showing saved balances, auto-refresh is off.
                    Image(systemName: "key")
                } else if !entry.isLive {
                    Image(systemName: "wifi.slash")
                }
                if let updated = entry.updatedTime {
                    Text(updated, style: .time)
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
    }
}

private struct Header: View {
    let entry: AccountsEntry
    let compact: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if let netWorth = entry.netWorth, !compact {
                Text(netWorth)
                    .font(.headline)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .privacySensitive()
                Text("net worth")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                Text("Accounts")
                    .font(compact ? .caption.weight(.semibold) : .headline)
            }
            Spacer(minLength: 0)
            Button(intent: RefreshAccountsIntent()) {
                Image(systemName: "arrow.clockwise")
                    .font(compact ? .caption : .footnote)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
        }
    }
}

private struct AccountRow: View {
    let account: SureWidgetAccount
    /// The balance to show (masked in privacy mode).
    let balance: String
    /// Payday countdown line, if this account has one; `soon` = today or tomorrow.
    let countdown: (text: String, soon: Bool)?
    let compact: Bool

    var body: some View {
        if compact {
            VStack(alignment: .leading, spacing: 0) {
                Text(account.name)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .privacySensitive()
                balanceText.font(.subheadline.weight(.semibold))
                countdownText
            }
        } else {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(account.name)
                        .font(.footnote)
                        .lineLimit(1)
                        .privacySensitive()
                    countdownText
                }
                Spacer(minLength: 8)
                balanceText.font(.footnote.weight(.semibold))
            }
        }
    }

    @ViewBuilder private var countdownText: some View {
        if let countdown {
            Text(countdown.text)
                .font(.caption2.weight(countdown.soon ? .semibold : .regular))
                .foregroundStyle(countdown.soon ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                .lineLimit(1)
        }
    }

    private var balanceText: some View {
        Text(balance)
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .foregroundStyle(account.isLiability ? Color.red : Color.primary)
            .privacySensitive()
    }
}

private struct LockScreenView: View {
    let entry: AccountsEntry

    /// Same indicators as the home screen layout: a key when auto refresh is
    /// off, no signal when the last refresh failed.
    private var statusIcon: String? {
        if entry.needsSetup { return "key" }
        if !entry.isLive { return "wifi.slash" }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(entry.accounts.prefix(statusIcon == nil ? 3 : 2))) { account in
                HStack {
                    Text(account.name)
                        .lineLimit(1)
                        .privacySensitive()
                    if let countdown = entry.countdown(for: account, short: true) {
                        Text("· " + countdown.text)
                            .lineLimit(1)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    Text(entry.balance(of: account))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .privacySensitive()
                }
                .font(.caption)
            }
            if let statusIcon {
                HStack(spacing: 4) {
                    Image(systemName: statusIcon)
                    if let updated = entry.updatedTime {
                        Text(updated, style: .time)
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
        }
    }
}

private struct EmptyStateView: View {
    let needsSetup: Bool
    let compact: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !compact {
                Image(systemName: "creditcard")
                    .font(.title3)
            }
            Text(needsSetup ? LocalizedStringKey("Open Sure, then More → Home Screen Widget")
                            : LocalizedStringKey("Couldn't reach your Sure server"))
                .font(.caption)
            if !needsSetup && !compact {
                Button(intent: RefreshAccountsIntent()) {
                    Label("Retry", systemImage: "arrow.clockwise").font(.caption)
                }
            }
        }
    }
}

// MARK: - Widget

struct SureAccountsWidget: Widget {
    let kind = "SureAccountsWidget"

    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: kind, intent: AccountsWidgetIntent.self, provider: AccountsProvider()) { entry in
            AccountsWidgetView(entry: entry)
        }
        .configurationDisplayName("Account Balances")
        .description("Your Sure account balances, refreshed automatically or with the refresh button.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .accessoryRectangular])
    }
}

@main
struct SureWidgetBundle: WidgetBundle {
    var body: some Widget {
        SureAccountsWidget()
    }
}
