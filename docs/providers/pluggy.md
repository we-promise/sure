# Connecting Your Bank with Pluggy

[Pluggy](https://pluggy.ai) is a banking and investment aggregator for Brazil, built on Open Finance. Connect it to Sure to sync your **accounts**, **transactions**, **credit cards** and **investments**.

> [!NOTE]
> Pluggy covers Brazilian institutions. For banks elsewhere, see [Plaid](plaid.md) and the other providers.

> [!IMPORTANT]
> Adding a Pluggy connection in Sure is an **admin** action. If you're not an admin, ask your Sure administrator to add it with your Pluggy details (see [Household](#each-person-uses-their-own-pluggy-accounts)).

> [!WARNING]
> The steps on Pluggy's side below were last checked on **9 December 2026**, against Pluggy's dashboard and documentation. Pluggy may have changed its dashboard, plans or connectors since. If a step no longer matches, follow [Pluggy's own guide](https://docs.pluggy.ai/pt/docs/guides/meu-pluggy-personal-use) and tell us so we can update this page.

## Before you start: two Pluggy sites

Pluggy has two sites with different jobs, and the setup uses both. Use the **same account (the same email)** on both.

| Site | What it is | What you do there |
| --- | --- | --- |
| **[Meu Pluggy](https://meu.pluggy.ai)** | Your personal Pluggy account, for your own data. Free. | Connect your banks, each through Open Finance in the bank's app. |
| **[Pluggy Dashboard](https://dashboard.pluggy.ai)** | Pluggy's site for developers. An *application* there holds the **Client ID** and **Client Secret** that Sure signs in with. | Link Meu Pluggy to an application, and copy its credentials and each bank's **Item ID**. |

How the pieces fit:

```
your banks ──Open Finance──▶ Meu Pluggy ──MeuPluggy connector──▶ your application in the Dashboard
                                                                  └─ one Item (Item ID) per bank ──▶ one Sure connection per bank
```

Personal use is free, for up to 5 banks of the same person, and keeps working after the Dashboard's trial ends. You don't need a paid plan, production access or due diligence: the Dashboard shows notices for all three (**Seu trial expirou**, **Fazer Upgrade Agora**, **Solicitar Acesso à Produção**, **Testar com dados reais**). Ignore them. They are for companies that read other people's data.

The Dashboard is in Portuguese; the steps below use its labels.

## Option A: Meu Pluggy (free, for personal use)

### 1. Connect your banks in Meu Pluggy

Create an account at [meu.pluggy.ai](https://meu.pluggy.ai) and connect each bank. Each one is authorized on its own, in the bank's app (CPF, then the approval in the app). A bank you add later needs its own authorization, and step 3 again.

### 2. Get the Client ID and Client Secret in the Dashboard

1. Sign in to [dashboard.pluggy.ai](https://dashboard.pluggy.ai) with the **same account** as Meu Pluggy. If you have no account there yet, create it with the same email.
2. Open **Aplicações**. Use the application that comes ready (**Pluggy Demo App**), or create one with **Novo** (named "Sure", say). Either works; what matters is that you use the same one in steps 3 and 4.
3. Copy the **Client ID** from the application's row.
4. The **Client Secret** is shown only once, when it is generated. If you didn't keep it, open the application (the ⚙ on its row) and click **Gerar novo secret**. Keep it somewhere safe, such as a password manager. That page also shows when the secret expires (**Vence em …**).

### 3. Authorize MeuPluggy in the application's Demo

1. On the application's row in **Aplicações**, click ▷ to open its **Demo**.
2. Click **Conectar Conta**.
3. Choose **MeuPluggy**: not your bank, and not the Sandbox (Pluggy Bank).
4. Sign in with your Meu Pluggy account and allow access. Each bank connected in Meu Pluggy becomes an item of this application.

If Pluggy asks for your CPF and an approval in the bank's app, you chose the bank itself instead of MeuPluggy: go back and choose **MeuPluggy**. If MeuPluggy isn't in the list, turn it on in **Customização → Conectores** (tab **Conectores Diretos**, group **Pessoal**).

### 4. Copy each bank's Item ID

Still in the Demo, the left column, **Itens Conectados**, lists one item per bank. They are all named **MeuPluggy**, so click each one to tell them apart: its **Contas** tab shows the bank and its accounts, and the **Item ID** is the code above the name, with a copy button next to it.

Keep the Item IDs: Pluggy offers no way to list Meu Pluggy items later other than this page.

> [!CAUTION]
> The trash icon next to each item deletes it from the application. Don't click it unless you mean to: Sure would stop reading that bank until you authorize MeuPluggy again.

### 5. Add the connections in Sure

Open **Settings → Bank sync → Pluggy**. For **each bank**, add a connection:

- **Connection name**: the bank (Sure renames a connection left at its default name after the bank, when it can tell which bank it is).
- **Credentials**: the Client ID and Client Secret from step 2. From the second bank on, pick **Same as …** one of your connections instead of typing them again.
- **Item ID**: that bank's, from step 4.

Sure checks the Item ID with Pluggy before saving. Click **Add Pluggy connection**, and the first sync starts.

### 6. Set up the accounts

After the first sync, the connection's card shows **Set Up New Accounts**: confirm which of the bank's accounts to add, and their types. See [After the first sync](#after-the-first-sync).

### Each person uses their own Pluggy accounts

A Meu Pluggy account holds one person's banks (Open Finance only shares a person's own accounts). In a household, **each person** does steps 1 to 4 with their own Meu Pluggy and Dashboard accounts, so each has their own application, Client ID and Client Secret.

In Sure, connections are added by an admin:

- If that person is an admin in Sure, they sign in as themselves and add their banks.
- Otherwise an admin adds them, typing **that person's** Client ID and Client Secret. Don't pick **Same as …** one of your own connections for someone else's bank: your application can't read their items, and Sure refuses the Item ID. Name the connection after the bank and the person ("Nubank · Ana"), since a connection added by you is otherwise named after you.

### Keeping it working

- **Updates**: Pluggy updates Meu Pluggy data once a day. **Sync** in Sure reads what Pluggy has; it can't make Pluggy read the bank sooner.
- **The authorization lasts a year.** MeuPluggy's access to your application expires one year after you granted it (step 3). Sure then shows the connection as **Needs attention**. Renew it by doing step 3 again. The bank may come back under a **new Item ID**: check the Demo (step 4), and if it changed, paste the new one into that connection's **Item ID** field in Sure.
- **Each bank's consent in Meu Pluggy** has its own expiry, set when you authorized the bank in step 1. When it expires, renew it in Meu Pluggy.
- **The Client Secret expires** on the date the application shows. Before then, generate a new one (**Gerar novo secret**, leaving the option to keep the old one checked, so it still works for 24 hours) and paste it into one of the connections that use it: Sure updates your other connections that used the old one.
- Deleting your Meu Pluggy account ends the access at once.

### Common problems

| What you see | Why | What to do |
| --- | --- | --- |
| Pluggy asks for CPF and the bank's approval in step 3 | You chose the bank, not **MeuPluggy** | Go back and choose **MeuPluggy** |
| "Contas de teste só podem conectar conectores sandbox" | MeuPluggy isn't on for the application | Turn it on in **Customização → Conectores** (Conectores Diretos, Pessoal); don't request production access |
| "Pluggy has no item with this ID for these credentials" in Sure | The Item ID is from another application, or another person's | Use the Item ID from the Demo of the application whose Client ID you entered |
| "Pluggy did not accept the client ID and secret" | Typo, or the secret expired or was replaced | Generate a new secret and paste it |
| A connection shows **Needs attention** | The yearly authorization, or the bank's consent in Meu Pluggy, expired | See [Keeping it working](#keeping-it-working) |
| You can't tell the MeuPluggy items apart | They are all named MeuPluggy | Click each one and read its **Contas** tab |

For problems on Pluggy's side, write to meu-suporte@pluggy.ai from your Meu Pluggy email, or ask in Pluggy's Discord.

## Option B: Pluggy Connect (commercial Pluggy plan)

With a commercial plan, you can connect a bank without copying Item IDs:

1. In **Settings → Bank sync → Pluggy**, enter your client ID and secret.
2. Click **Open Pluggy Connect**, choose your bank and log in. The connection is created when the widget finishes.

When such a connection's login fails or its consent expires, open it in **Settings → Bank sync → Pluggy** and click **Reconnect**: you log in again through Pluggy Connect on the same connection, and it syncs. Deleting a Pluggy Connect connection first asks Pluggy to delete its item, which wipes the stored bank login and revokes the consent. When Pluggy cannot be reached, or is busy, nothing is removed: the connection and its accounts stay as they were, and you can delete it again later. When Pluggy refuses the delete for good (it no longer accepts the client ID and secret, say), the connection is removed in Sure anyway, with the reason in the debug log; and a connection deleted before its first sync was never read as a Pluggy Connect item, so nothing is sent. In both cases check the Pluggy dashboard, and delete the item there if it is still listed. Meu Pluggy items are never deleted at Pluggy.

## After the first sync

- **Accounts wait for you to set them up.** After a connection's first sync, its card shows **Set Up New Accounts**: each account Pluggy reports is listed with its type already chosen from Pluggy's (checking or savings account, credit card, or an **Investments** account for the bank's investments), and you confirm, change or skip it. Accounts Pluggy reports later show up the same way.
- **Money a bank sets aside** (a Mercado Pago "Cofrinho", for example) is reported by Pluggy apart from the account's balance. Sure lists it under **Set Up New Accounts** as a savings account of its own, named after the connection. When the bank no longer reports it, its balance goes to zero, or it leaves the list if you never set it up.
- **Transactions** are read in full on the first sync, then from 60 days before the last time the account's transactions were all read and imported, so card purchases that stay pending until their bill closes are updated. A card purchase already on a bill counts as posted. Pending transactions follow the instance's "include pending transactions" setting (`PLUGGY_INCLUDE_PENDING=0` or `1` overrides it).
- **Transactions Pluggy stops reporting** inside the period it just read (some, like a card bill payment or a refund, come back under a new id, and a card authorization that never posts goes away) are removed, so they are not counted twice. One you edited (category, notes, tags, a confirmed transfer, a split) is kept instead. Either way the debug log names its Pluggy id. One sync removes at most 5 of them, or 10% of the account's Pluggy transactions when that is more; the rest go on the next syncs. A transaction dated on the first day of the period read is left alone, since the read may have started partway through that day.
- **A credit card's balance** is Pluggy's (the limit in use) less the installments of the coming bills, which are imported as scheduled transactions on their bill's month. Each enters the balance on its date, and the account's projected balance is Pluggy's figure.
- **Foreign card purchases** are booked in the card's currency, at the amount the bill charges, with the original amount kept on the transaction.
- **Moves between your own accounts and into or out of investments** are kept out of budgets and income, from Pluggy's category (same person transfer, investments). A cash withdrawal still counts as spending, and interest and dividends as income. When both sides are in Sure, matching them as a transfer still works, and a confirmed transfer, or a transaction you edited, keeps its own type.
- **Investments** import their current positions on every sync, and their purchases and redemptions as trades. Fixed income (CDBs, Tesouro Direto, LCIs…) has no market price, so between two prices Pluggy gives, Sure estimates its value at a constant daily rate. Listed assets (stocks, FIIs, ETFs, BDRs) take market prices from B3. Anything else (fixed income, funds, pension plans) gets a security of its own, with a ticker that starts with `PLUGGY:`, so it is never confused with a security you or another provider created.
- **Investment cash**: Pluggy investments hold no cash, so each purchase comes with a contribution into the investment account and each redemption with a withdrawal out of it. When the money moved through a bank account of the same connection, Sure finds it there by the exact amount within a few days, including several purchases, or several redemptions, a bank settles as one transaction. When Pluggy files that bank transaction under investments, the two are linked as a transfer with nothing for you to do. Any other transaction of the same amount is only suggested as a transfer, for you to confirm or reject, since a Pix of the same value would fit as well. A contribution you edited or matched yourself is left as it is. Whether contributions count as spending is the **Count investing as spending** preference.
- **Interest and coupons** are not imported on the investment: they are paid into your bank account, which reports them. The investment's value falls by what was paid with no income beside it, so a position that pays coupons shows a lower return in Sure than it had.
- **Accounts Pluggy stops listing** are removed if nothing is linked to them; a linked one keeps its history.

## When a connection needs attention

A connection's card shows **Needs attention** when Pluggy can no longer update the bank: its login failed, it waits for an MFA code, the authorization was revoked or the consent expired. Pluggy keeps serving the data it read last, so balances stay but stop updating. With Meu Pluggy (Option A), renew what expired, as [Keeping it working](#keeping-it-working) explains; with Pluggy Connect (Option B), use **Reconnect**. Then sync.

Two warnings show the same way while the data still arrives: a consent that ends within 14 days, and a bank Pluggy has not updated for 3 days (a Meu Pluggy connection can stop refreshing while Pluggy keeps answering with the data it read last, and Sure cannot make it update). **Settings → Bank sync** lists them too. Renew the consent, or update the bank at meu.pluggy.ai, before the data stops.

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
- **Investment cash is matched only within one connection.** A purchase paid from another bank, or older than the bank account's history, keeps its contribution with no transfer. Sure may still suggest one, as for any provider; nothing changes until you confirm it.
- **Investment movements can be incomplete.** Itaú, for example, reports fewer investment movements than the "Aplicação" entries on its checking account. The investment's balance still follows Pluggy's positions.
- **A position Pluggy sends without a value** keeps the last value Sure has for it, and the debug log says so; one that never had a value adds nothing to the balance.
- **A position Pluggy sends with an amount and no units** keeps the units it last had. If you bought or redeemed in between, the estimated value between two syncs can be off; the balance always uses Pluggy's amount.
- **The same security listed more than once** by a bank (two applications in one fund) is one position in Sure, with the units and amounts added up.
- **Meu Pluggy doesn't tell Sure which bank a connection is**: its API reports Meu Pluggy itself as the institution. Sure recognizes the most common banks from the bank code of the connection's bank account, names the connection after it unless you already named it, and shows the bank's icon from Pluggy on its accounts (for most of those banks). A connection with only a credit card, or a bank Sure doesn't list, keeps its name: type the bank's name in the connection's **Connection name** field.
- **A credit card payment can show up before the account that paid it.** Pluggy refreshes each account on its own, and a bank can post the card's credit before the checking account's debit (Nubank does, by a day or more). Until both are in, the card's "Pagamento recebido" is an uncategorized inflow, counted as income. The sync that brings the debit suggests the two as a credit card payment; open it and click **Confirm match**, and only then does the credit stop counting as income. Meanwhile leave it as it is: don't categorize it or match it by hand.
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
