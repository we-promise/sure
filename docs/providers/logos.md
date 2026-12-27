# Account, Merchant and Security Logos

Sure supports custom account icons and integrates with the [Brandfetch Logo Link](https://brandfetch.com/developers/logo-api) service to provide logos for accounts, merchants and securities.
Logos are currently matched in the following ways:

- For accounts, icons are discovered using the institution domain, supplied by a bank sync provider or entered manually. In the account form under **Additional details → Icon**, you can pick an icon from the App Store, Google Play, RuStore or favicon services, upload your own image, or choose Brandfetch when configured. Plaid is not required; uploads and discovery from other services work without a Brandfetch Client ID. Uploaded or manually picked icons are preserved during automatic updates.
- For merchants, logos are matched via the merchant's website FQDN. The website comes from the bank sync provider (e.g. Plaid, Akahu) or from an AI provider that matches it to the merchant name. A logo the provider already supplies is kept
- For securities, logos are matched using the ticker symbol

> [!NOTE]
> Currently ticker symbol matching cannot specify the exchange and since US exchanges are prioritized, securities from other exchanges might not have the right logo.

## Enabling Brandfetch Integration

A Brandfetch Client ID is required and to obtain a client ID, sign up for an account [here](https://brandfetch.com/developers/logo-api).

Once you enter the Client ID into the Sure settings under the `Self-Hosting` section, logos from Brandfetch integration will be enabled.
Alternatively, you can provide the client id using the `BRAND_FETCH_CLIENT_ID` environment variable to the web and worker services.

Merchants that already have a website but no logo, for example because they were matched before the Client ID was configured, get their logo on the next sync.

![CLIENT_ID screenshot](logos-clientid.png)

## Look up a missing merchant icon with Context.dev

On a self-hosted instance without Brandfetch, an administrator who manages instance settings can look up a single family merchant's icon with [Context.dev Brand](https://docs.context.dev/brand/overview.md). This is optional. The server owner provides the API key and pays for lookups. Uploaded logos, provider merchants and existing image links are left alone.

1. Set `CONTEXT_DEV_API_KEY` on the web service through your secret manager. Leave the Brandfetch client ID empty. Set `REDIS_URL` so all web workers use the same Redis cache and restart the web service.
2. In **Settings → Merchants**, create a family merchant named Linear with website `linear.app`. Save the merchant. This does not request an icon.
3. Open the merchant menu and select **Find icon with Context.dev**. Check the domain and estimated cost. Close the dialog to cancel, or select **Look up and use this icon** to send the request.
4. When a matching square PNG is available, its icon replaces the initials. Select **Remove Context.dev icon** to remove the link. Changing the website also clears it. Removing the API key stops new lookups. Previously saved links can still be removed.

Sure sends the confirmed domain and the lookup type to Context.dev over HTTPS. No transaction or household fields are included. Use a public registrable domain without paths, credentials, queries or private subdomains. The server checks a public PNG on `media.brand.dev` without sending the API key. Sure saves only the public URL. Browsers that display the icon contact that host directly, so it receives their IP addresses. Availability of an external link can change.

The lookup action is hidden without a Redis cache. If Redis cannot reserve the quota, Sure skips the lookup. Administrators can inspect failed requests in **Settings → Debug** by filtering for `context_dev`. Entries record the stage and failure reason without the domain, image URL, response body or API key.

The server allows one attempt per minute across the instance. A lookup currently costs an estimated 10 credits. An unsuccessful image check may still use credits. A timeout, a missing icon, a provider error or a concurrent edit leaves the merchant unchanged. No automatic retries, bulk requests or lookups during imports are performed.
