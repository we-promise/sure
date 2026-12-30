# Setting Up openfeed (Australian Banks, Alpha)

[openfeed](https://openfeed.au) connects Australian bank accounts to Sure through the [Consumer Data Right](https://www.cdr.gov.au/) (CDR). You sign in to openfeed once and choose which accounts to share, from as many banks as you like. Sure can read those accounts. It cannot move money.

> [!NOTE]
> This integration is in alpha, so expect some rough edges. openfeed covers Australian banks only. If you're outside Australia, see the other provider integrations in the [onboarding guide](/docs/onboarding/guide.md).

Each household registers its own app at openfeed. The app is how openfeed identifies your copy of Sure.

## 1. Create an openfeed Account

1. Go to [openfeed.au](https://openfeed.au) and sign up.
2. Connect your banks there.

## 2. Set Your Timezone and Create Keys in Sure

1. In Sure, go to **Settings > Preferences** and set your **Timezone** before you connect. Without one, Sure dates openfeed transactions in Sydney time but uses UTC everywhere else, so for part of each day new transactions are dated tomorrow.
2. Go to **Settings > Bank sync** and open **openfeed**. Only an admin can do this.
3. Click **Create keys**.
4. Copy the text under **Public keys for your openfeed app**.

Sure keeps the matching private keys. You never need to copy those.

## 3. Register an App at openfeed

1. Go to [app.openfeed.au/registered-apps/new](https://app.openfeed.au/registered-apps/new).
2. Give the app a name you'll recognise, such as "Sure".
3. Enter a **Privacy policy URL**. openfeed requires one and shows it on the consent screen. If you host Sure yourself, you can give the address of your own Sure or any page you control.
4. Under **Requested scopes**, tick only "Banking accounts and transactions" (`openfeed-au:data:banking:read`).
5. Under **Public key source**, choose **Paste JWKS JSON** and paste the public keys you copied.
6. Leave the public catalogue option off, then register the app. You don't need to register any redirect addresses.
7. Copy the **Client ID**, which starts with `app-`. Then click **Go to app settings** and copy the **App ID** too.

## 4. Connect

1. Back in Sure, paste the **App ID** and **Client ID** into the openfeed panel and click **Save**.
2. Click **Connect to openfeed** and sign in.
3. Choose the accounts to share. openfeed then sends you back to Sure.

## 5. Link Your Accounts

1. On the **Accounts** page, find the openfeed connection and click **Set Up New Accounts**.
2. Check the type of each account. Pick **Skip this account** for any you don't want.
3. Pick the date each account's history should start from. The default is 90 days ago.
4. Click **Create Accounts**.

To link an account you already have in Sure, open that account's menu and choose **Link with provider**. Its history starts 90 days ago, or from the date you chose if you set one for that openfeed account before. Sure merges a transaction you entered by hand with the bank's when the amount, currency and date line up, and keeps both otherwise, so check for duplicates after the first sync.

## Credits

openfeed charges in credits. See [openfeed's pricing](https://openfeed.au/pricing) for current prices. One connection covers all the banks you share through it.

## What Is Imported

- **Transactions:** posted and pending ones. See [Pending transactions](#pending-transactions).
- **Balances:** read from your bank on every sync. If a bank has no live balance for an account, Sure keeps the last one. A new account without one starts at 0.
- **Loans:** the interest rate, start date, original amount and term, when the bank gives them and the field is empty. On a variable loan, Sure also records later rate changes.

Sure doesn't update an account while it's disabled.

Sure keeps rereading the last week of activity on each account, counted back from its newest posted transaction. This catches transactions the bank posted late. If a pending transaction is older than that, Sure rereads from its date instead, but never from before the start date you chose. If you delete a transaction from the days Sure rereads, the next sync can bring it back, even if the account has been quiet for months.

### Pending transactions

By default pending transactions are imported too. They are marked **Pending** and don't count towards your balances. If the bank posts one under the same id, it becomes the posted transaction and keeps your category and notes. If you edited the transaction while it was pending, Sure keeps your version, including its amount and date. Check the amount if the bank posted a different one.

If the bank posts it under a new id, Sure matches by amount. Unless it matches one you entered by hand, the posted transaction takes over the pending one, with your category and notes and its original date, if that is the only pending transaction with exactly that amount and currency dated on the same day or up to 8 days before. An unrelated transaction with the same amount can take it over too. A pending transaction you excluded is never matched. Without a match, the posted transaction is added as a new one, and the pending one is removed once the bank stops listing it. If you edited or excluded the pending one, Sure keeps it. If Sure marks it as a possible duplicate, it stays **Pending** until you merge the two or dismiss the suggestion. Otherwise it becomes a normal transaction, so the same purchase can appear twice. Delete the one you don't want.

A pending transaction never takes over one you entered by hand, so you may see both. If the bank posts it under a new id, the posted transaction can take over the one you entered instead. The pending one is then removed once the bank stops listing it, unless you edited or excluded it. If both are still there after that, delete one of them.

If the bank stops listing a pending transaction, such as a released hold, the next sync removes it. If you edited or excluded it, it stays in Sure as a normal transaction instead, so delete it if the purchase never went through. Attaching a file counts as an edit. These don't: picking a category straight from the transaction list, matching a transfer, and changing only the category, merchant or tags through the AI assistant or the API. To be sure a pending transaction is kept, open it and change it there.

A hold stays in Sure for as long as the bank lists it, unless it is older than the history start date you chose.

If you host Sure yourself, you can import only posted transactions by turning off **Include pending transactions** under **Settings > Self-Hosting**. That setting is shared with other providers. The next time Sure fetches each account's transactions from the bank, the pending ones already in Sure are removed, except any you edited or excluded, which stay as normal transactions.

### Loan rates

Sure fills in a rate only when the bank reports exactly one rate with no tiers. If it reports several, or only a discount, introductory or penalty rate, you need to enter the rate yourself.

Banks don't all write rates the same way. Sure reads a value below 1 as a fraction, so 0.066 becomes 6.6%, and a value of 1 or more as a percentage. If a value below 1 would give a rate above 30%, Sure leaves it out, so enter the rate yourself. If your rate really is 0.3% or less, it will come out 100 times too high. Correct it on the loan.

On a variable loan, also correct the row under **Rate changes**, or add one dated today. Changing only the interest rate isn't enough, because the next sync would add the bank's figure as a new rate change. Once you have edited the rate changes, Sure stops adding the bank's, so enter later ones yourself.

## Troubleshooting

**The openfeed sign-in has ended**
Go to **Settings > Bank sync**, open **openfeed** and click **Reconnect to openfeed**. Your accounts and their history stay in Sure.

**Credits ran out**
The connection shows an error saying your credits have run out. Syncs fail until you add more at openfeed. You don't need to reconnect afterwards.

**A balance isn't changing**
Some banks don't give openfeed a live balance for every account. Transactions still sync.

**An account is missing, or you want to stop sharing one**
Open the openfeed panel in **Settings > Bank sync** and click **Change shared accounts**. If a linked account stops being shared, its history stays in Sure but isn't updated, and the connection's sync summary shows a warning.

Sure keeps that account's last week of transactions, up to its newest posted one, and any pending ones. If you delete one of these, the next sync brings it back, and a pending one stays **Pending**. Turn on **Exclude** on the transaction to keep it out of your budgets and reports, or choose **Unlink from provider** in the account's menu before you delete it.

If you skipped the account during setup, add it with **New account** on the Accounts page, or use **Link with provider** in an existing account's menu.

**Disconnecting**
On the **Accounts** page, open the openfeed connection's menu and choose **Delete connection**. The accounts and their transactions stay in Sure. Sure also ends its own access at openfeed. The sharing itself stays active there and keeps using credits until you end it in your openfeed dashboard.

**Sync errors**
Sync failures are recorded in Sure's debug log (super admin: **Settings > Debug**).
