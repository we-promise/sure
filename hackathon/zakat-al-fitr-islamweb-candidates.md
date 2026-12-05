# Zakat al-Fitr: Islamweb candidate references

> **Candidates: not approved, not in `config/fitr/references.yml`.**
> Nothing here is a verified reference. The owner signs off each entry
> after reading the fatwa itself.

Gathered on 2026-12-05 during Phase 2, restricted to islamweb.net.

## How this list was made, and what's missing

- Web searches limited to `islamweb.net` found the pages below.
- **None of the pages could be opened.** `www.islamweb.net` does not
  resolve from the session's network, so no fatwa text was read. For that
  reason this file has **no exact quotes, no fatwa dates and no
  confirmed titles beyond the search result titles**.
- The "Search summary" column is the search tool's own summary of the
  result. It is **not** a quote and may be wrong. Do not copy it into
  `references.yml`.
- The fatwa number is taken from the URL (`/ar/fatwa/<number>/`).
- Nothing found gives a **per-country or per-year cash amount**. Every
  candidate is general (a sa' in kg, or whether cash is allowed). Under the
  plan, a `references.yml` entry needs a region and a Hijri year, so none of
  these can become an entry as they stand: at most they could back the
  food quantity of an entry the owner scopes to a region and year.

To finish this: allow `www.islamweb.net` in the session's network
settings (or read the pages yourself), then for each page record the
date shown, the exact Arabic sentence, and decide the entry.

## Amount: one sa' in kilograms of staple food

| # | URL | Fatwa no. | Search result title | Search summary (unverified, not a quote) | Entry it could justify, if confirmed |
|---|---|---|---|---|---|
| 1 | https://www.islamweb.net/ar/fatwa/26376/ | 26376 | الصاع النبوي بالرطل وبالكيلو | Converts the Prophetic sa' to rotl and kg. | Food quantity per person (kg) only; region and year must come from the owner. |
| 2 | https://www.islamweb.net/ar/fatwa/274612/ | 274612 | تحديد الصاع النبوي وضبط مقداره | Says the sa' weight in kg depends on the food weighed; gives a range of roughly 2.04 to 2.75 kg. | Shows that kg values are food-dependent; supports labelling the food_type with the quantity. |
| 3 | https://www.islamweb.net/ar/fatwa/139845/ | 139845 | مقدار زكاة الفطر لشخص متوسط الدخل | One sa' for everyone, fixed over the years; about 3 kg of rice or a little less. | food_type rice, about 3 kg, unit kg; region/year from owner. |
| 4 | https://www.islamweb.net/ar/fatwa/186575/ | 186575 | زكاة الفطر مقدارها الصنف الذي تدفع منه توزيعها | Amount, which staple food, and distribution; one sa' of the country's staple, about 3 kg. | food_type = local staple, about 3 kg. |
| 5 | https://www.islamweb.net/ar/fatwa/934/ | 934 | مقدار الصاع بالجرام | The sa' in grams (no figure in the summary). | Food quantity in g/kg, once read. |
| 6 | https://www.islamweb.net/ar/fatwa/265213/ | 265213 | مقدار زكاة الفطر | No content in the summary. | Unknown until read. |
| 7 | https://www.islamweb.net/en/fatwa/89596/ | 89596 | Cooking the food for Zakatul-Fitr before distributing it | Uses 2,480 g for one sa' of dates or barley. | food_type dates or barley, 2480 g (2.48 kg). |
| 8 | https://www.islamweb.net/en/fatwa/113980/ | 113980 | Who gives out Zakat Al-Fitr on behalf of a daughter who has wealth | About 2.5 kg of the most common local staple. | About 2.5 kg of the local staple. |
| 9 | https://www.islamweb.net/ar/article/135206/ | (article, not a fatwa) | أحكام زكاة الفطر | About 2.04 kg of wheat, other foods in proportion. | Article, not a fatwa. Decision C requires fatwas, so the owner decides whether articles count. |
| 10 | https://www.islamweb.net/en/article/236242/ and https://islamweb.net/en/article/236245/ | (articles) | Rulings of Zakatul-Fitr I and II | About 2.176 to 2.25 kg; about 2.25 kg of wheat. | Articles, not fatwas (see #9). |

## Paying in cash (qimah)

| # | URL | Fatwa no. | Search result title | Search summary (unverified, not a quote) | What it could justify, if confirmed |
|---|---|---|---|---|---|
| 11 | https://www.islamweb.net/ar/fatwa/929/ | 929 | يجوز دفع زكاة الفطر من الطعام أو قيمته نقداً | The title says food or its cash value may be paid; summary attributes cash to the Hanafis and Ibn Taymiyya when it benefits the poor. | `cash_permitted: true` for an entry built on it; the cash amount would still need a source. |
| 12 | https://www.islamweb.net/ar/fatwa/71201/ | 71201 | حكم إخراج زكاة الفطر نقدا | The ruling on paying in cash; the disagreement between the majority and the Hanafis. | Whether cash is permitted; read before deciding. |
| 13 | https://www.islamweb.net/ar/fatwa/100582/ (also https://fatwa.islamweb.net/fatwa/index.php?Id=100582&Option=FatwaId&page=showfatwa) | 100582 | من أخرج زكاة الفطر نقداً هل يجب عليه إعادة إخراجها طعاما | Whether someone who paid cash must pay again in food. Summaries conflict on its answer. | Read before deciding; the summaries disagree. |
| 14 | https://www.islamweb.net/ar/fatwa/61783/ | 61783 | إخراج زكاة الفطر نقودا جهلا بالحكم | Paid cash out of ignorance need not repay; recommends food from then on unless there is a need. | Suggests `cash_permitted` with conditions, which the current schema can't express (true/false only). |
| 15 | https://www.islamweb.net/ar/fatwa/140294/ | 140294 | تفصيل كلام أهل العلم في إخراج القيمة في الزكاة | Calls it ijtihadi; majority view safest; cash view may be relied on for a clear benefit. | Same as #14. |
| 16 | https://www.islamweb.net/ar/fatwa/6372/ | 6372 | قول ابن تيمية في شأن إخراج القيمة في زكاة الفطر | Ibn Taymiyya's position on paying the value. | Background for #11 to #15. |
| 17 | https://www.islamweb.net/amp/ar/fatwa/37592/ | 37592 | القائلون بإخراج القيمة في زكاة الفطر | Who held that the value may be paid. | Background. |
| 18 | https://www.islamweb.net/ar/fatwa/307087/ | 307087 | حكم إخراج القيمة ومقدارها في زكاة الفطر وكفارة اليمين | Ruling on paying the value and its amount. | Possibly how to compute a cash amount from the food quantity. |
| 19 | https://www.islamweb.net/ar/fatwa/40882/ | 40882 | من الاحتياط والورع إخراج زكاة الفطر طعاما لا قيمة | The title says food rather than value is the cautious choice; summary says cash allowed for a clear benefit, valued at about 2.5 kg of good wheat or 3 kg of rice in local currency. | `cash_permitted` with conditions; food quantity 2.5 kg wheat or 3 kg rice. |

## Per-country or per-year amounts

None found. A search for current-year cash amounts in shekels, riyals or
dinars on islamweb.net returned only the general fatwas above. This matches
plan decision 1: expect most regional cash values to be user-provided.

## Questions for the owner

1. The kg figure depends on the food (about 2.04 to 3 kg across these
   pages). Which food and figure should an entry use for your region, and
   from which fatwa?
2. Several pages permit cash only conditionally (a clear benefit to the
   poor). `cash_permitted` is true/false: should conditional permission
   count as true, with the condition in `supports`?
3. Do Islamweb articles (#9, #10) count as sources, or fatwas only?
