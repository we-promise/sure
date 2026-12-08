# Connecting Your Bank with Pluggy

[Pluggy](https://pluggy.ai) is a banking and investment aggregator for Brazil, built on Open Finance. Connect it to Sure to sync your **accounts**, **transactions**, **credit cards** and **investments**.

> [!NOTE]
> Pluggy covers Brazilian institutions. For banks elsewhere, see [Plaid](plaid.md) and the other providers.

> [!IMPORTANT]
> Setting up a data provider is an **admin** action. If you're not an admin, ask your Sure administrator to configure Pluggy.

> [!WARNING]
> The steps on Pluggy's side below were last checked on **7 December 2026**, against Pluggy's documentation. Pluggy may have changed its dashboard, plans or connectors since. If a step no longer matches, follow Pluggy's own instructions and tell us so we can update this page.

Each bank is **its own connection** in Sure. Connections from the same Pluggy application share its client ID and secret, and when you add a second bank you can copy them from one of your own connections.

## Option A: Meu Pluggy (free, for personal use)

[Meu Pluggy](https://meu.pluggy.ai) lets you share your own banks' data with a Pluggy application of your own, for free.

1. **Connect your banks in Meu Pluggy.** Sign in at [meu.pluggy.ai](https://meu.pluggy.ai) and connect each bank through Open Finance.
2. **Create an application.** In the [Pluggy dashboard](https://dashboard.pluggy.ai), add the **MeuPluggy** connector to your application and create a development application. Copy its **client ID** and **client secret**. New applications start with sandbox connectors only; MeuPluggy is what reaches your real banks.
3. **Authorize MeuPluggy for each bank** in the application's demo (Pluggy Connect inside the dashboard). Each authorization creates one **Item**, one per bank.
4. **Copy each Item ID** from the dashboard.
5. In Sure, open **Settings → Bank sync → Pluggy** and add a connection per bank: its client ID and secret (or "Same as" one of your connections) and its **Item ID**. Sure checks the Item ID with Pluggy before saving it.

When a bank's consent is renewed in Meu Pluggy, it may come back under a new Item ID: paste it into that connection's **Item ID** field.

## Option B: Pluggy Connect (commercial Pluggy plan)

With a commercial plan, you can connect a bank without copying Item IDs:

1. In **Settings → Bank sync → Pluggy**, enter your client ID and secret.
2. Click **Open Pluggy Connect**, choose your bank and log in. The connection is created when the widget finishes.

When such a connection's login fails or its consent expires, open it in **Settings → Bank sync → Pluggy** and click **Reconnect**: you log in again through Pluggy Connect on the same connection, and it syncs. Deleting a Pluggy Connect connection first asks Pluggy to delete its item, which wipes the stored bank login and revokes the consent. When Pluggy cannot be reached, or is busy, nothing is removed: the connection and its accounts stay as they were, and you can delete it again later. When Pluggy refuses the delete for good (it no longer accepts the client ID and secret, say), the connection is removed in Sure anyway, with the reason in the debug log; and a connection deleted before its first sync was never read as a Pluggy Connect item, so nothing is sent. In both cases check the Pluggy dashboard, and delete the item there if it is still listed. Meu Pluggy items are never deleted at Pluggy.

## After the first sync

- **Accounts wait for you to set them up.** After a connection's first sync, its card shows **Set Up New Accounts**: each account Pluggy reports is listed with its type already chosen from Pluggy's (checking or savings account, credit card, or an **Investments** account for the bank's investments), and you confirm, change or skip it. Accounts Pluggy reports later show up the same way.
- **Money a bank sets aside** (a Mercado Pago "Cofrinho", for example) is reported by Pluggy apart from the account's balance. Sure lists it under **Set Up New Accounts** as a savings account of its own, named after the connection.
- **Transactions** are read in full on the first sync, then from 60 days before the last time the account's transactions were all read and imported, so card purchases that stay pending until their bill closes are updated. A card purchase already on a bill counts as posted. Pending transactions follow the instance's "include pending transactions" setting (`PLUGGY_INCLUDE_PENDING=0` or `1` overrides it).
- **Transactions Pluggy stops reporting** inside the period it just read (some, like a card bill payment or a refund, come back under a new id, and a card authorization that never posts goes away) are removed, so they are not counted twice. One you edited (category, notes, tags, a confirmed transfer, a split) is kept instead. Either way the debug log names its Pluggy id. One sync removes at most 5 of them, or 10% of the account's Pluggy transactions when that is more; the rest go on the next syncs. A transaction dated on the first day of the period read is left alone, since the read may have started partway through that day.
- **Foreign card purchases** are booked in the card's currency, at the amount the bill charges, with the original amount kept on the transaction.
- **Investments** import their current positions on every sync, and their purchases and redemptions as trades. Fixed income (CDBs, Tesouro Direto, LCIs…) has no market price, so between two prices Pluggy gives, Sure estimates its value at a constant daily rate. Listed assets (stocks, FIIs, ETFs, BDRs) take market prices from B3.
- **Investment cash**: Pluggy investments hold no cash, so each purchase comes with a contribution into the investment account and each redemption with a withdrawal out of it. Sure suggests matching them with your bank account's side as transfers; nothing changes until you confirm a suggestion. Whether contributions count as spending is the **Count investing as spending** preference.
- **Interest and coupons** are not imported on the investment: they are paid into your bank account, which reports them.
- **Accounts Pluggy stops listing** are removed if nothing is linked to them; a linked one keeps its history.

## When a connection needs attention

A connection's card shows **Needs attention** when Pluggy can no longer update the bank: its login failed, it waits for an MFA code, the authorization was revoked or the consent expired. Pluggy keeps serving the data it read last, so balances stay but stop updating. Renew the consent in Meu Pluggy (Option A) or use **Reconnect** (Option B), then sync.

Pluggy limits requests per minute. A sync that hits the limit waits the time Pluggy asks for (up to a minute) and tries again.

## What works and what doesn't

Pluggy support is **alpha**. It has been used daily, through **Meu Pluggy**, with Nubank, C6 Bank, Itaú and Mercado Pago: their checking accounts, Nubank and C6 credit cards, investments in CDBs and Tesouro Direto, and a Mercado Pago cofrinho. **Pluggy Connect**, loans and listed assets (stocks, FIIs, ETFs) are covered by automated tests only, not yet with a real bank. Other banks and account types may work, but nobody has confirmed it yet.

Works:

- Balances and transactions of checking accounts and credit cards, pending card purchases, and foreign card purchases.
- Investment positions on every sync, with purchases and redemptions as trades, and money a bank sets aside as a savings account.
- Connections that need the user, Reconnect (Pluggy Connect), and syncs that hit Pluggy's rate limit.

Doesn't, or only partly:

- **Investment taxes and transfers** (Pluggy's `TAX` and `TRANSFER` movements) are not imported. A redemption's tax shows only as the fee on its trade.
- **Fixed-income values between two prices are estimates**, at a constant daily rate. They are close to the bank's figure, not equal to it.
- **Some redemptions can't be matched as transfers.** When a bank pays several redemptions in one credit (Nubank does), the investment side has one withdrawal per investment, so no 1:1 match exists. Those withdrawals stay out of spending.
- **Investment movements can be incomplete.** Itaú, for example, reports fewer investment movements than the "Aplicação" entries on its checking account. The investment's balance still follows Pluggy's positions.
- **A position Pluggy sends without a value** keeps the last value Sure has for it, and the debug log says so; one that never had a value adds nothing to the balance.
- **A position Pluggy sends with an amount and no units** keeps the units it last had. If you bought or redeemed in between, the estimated value between two syncs can be off; the balance always uses Pluggy's amount.
- **The same security listed more than once** by a bank (two applications in one fund) is one position in Sure, with the units and amounts added up.
- **Meu Pluggy doesn't tell Sure which bank a connection is**: its API reports Meu Pluggy itself as the institution. Sure recognizes the most common banks from the bank code of the connection's bank account, names the connection after it unless you already named it, and shows the bank's icon from Pluggy on its accounts (for most of those banks). A connection with only a credit card, or a bank Sure doesn't list, keeps its name: type the bank's name in the connection's **Connection name** field.
- **A credit card payment can show up before the account that paid it.** Pluggy refreshes each account on its own, and a bank can post the card's credit before the checking account's debit (Nubank does, by a day or more). Until both are in, the card's "Pagamento recebido" is an uncategorized inflow, counted as income, and Sure marks it **Awaiting debit**. The sync that brings the debit suggests the two as a credit card payment and the mark goes away; open it and click **Confirm match**, and only then does the credit stop counting as income. Meanwhile leave it as it is: don't categorize it or match it by hand. If no debit is matched within 5 days, the mark becomes **Match payment**: match it by hand with the account that paid it, or, if that account isn't in Sure, give it a category.
- **Accounts without a name in Pluggy can't be linked.** Set a name on Pluggy's side and sync again.
- **No webhooks**: changes reach Sure on its next sync, not as they happen.

If something here is out of date, or you've used a bank or account type not listed above, tell us so we can update this page.

## Configuration

| Variable | Default | Meaning |
| --- | --- | --- |
| `PLUGGY_API_BASE_URL` | `https://api.pluggy.ai` | Pluggy's API. |
| `PLUGGY_INCLUDE_PENDING` | _(the instance setting)_ | `0` leaves pending transactions out, `1` imports them. |
| `PLUGGY_INCLUDE_SANDBOX` | on in development and test | `1` lists Pluggy's sandbox banks in Pluggy Connect. |
| `PLUGGY_REDIRECT_URL` | `sureapp://oauth/callback` | Where Pluggy Connect returns after a bank's OAuth login. |

Sure does not receive Pluggy's webhooks: connections sync on Sure's schedule, or when you click **Sync**.

---

← Back to the [Onboarding Guide](../onboarding/guide.md)
