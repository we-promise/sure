# Stage 1 — Product & User Flow Research
## Sure App & Zakat Feature

**Deliverable:** Partner 1 — Application understanding and research handoff.

الهدف من هذا البحث هو تحديد البيانات المالية الموجودة في Sure، علاقتها بالزكاة، المعلومات الناقصة، ومخاطر الحساب قبل الانتقال إلى Stage 2. المصطلحات التقنية بالإنجليزية والشرح بالعربية، كما في الملخص الأصلي.

> **Research status:** هذا مستند بحث وتصميم مبدئي، وليس إثباتاً بأن جميع الميزات اختُبرت داخل نسخة الهاكاثون. واجهتا Transaction Details وBill Details موثقتان من النص الذي شاركته المستخدمة؛ باقي الواجهات والحقول تحتاج مطابقة مع النسخة الفعلية والكود. الأحكام الفقهية والأولويات المقترحة تحتاج اعتماد الفريق.

## 1. Application Overview

Sure هو تطبيق لإدارة الأموال الشخصية والعائلية، يتابع الممتلكات والديون والدخل والمصاريف والاستثمارات والالتزامات والأهداف المالية. ميزة الزكاة المقترحة تضيف طبقة تصنيف وحساب فقهي فوق النظام المالي الموجود، بدل بناء نظام مالي جديد.

| Interface | What the user does | Data useful for Zakat | Priority |
|---|---|---|---|
| Dashboard | يشوف ملخص الوضع المالي | Assets, Liabilities, Net Worth, History | High |
| Accounts | يضيف ويتابع الحسابات | Balance, Type, Currency, Ownership | Critical |
| Account Details | يراجع تفاصيل الحساب | Current and historical balances | Critical |
| Transactions | يسجل ويتابع الحركات | Amount, Date, Account, Type | Critical |
| Transaction Details | يعدل ويحذف ويربط المعاملات | Transfers, Debt Payments, Splits | Critical |
| Bills | يتابع الفواتير والأقساط | Due Date, Remaining, Paid Amount | High |
| Bill Details | يربط الاستحقاقات بالدفعات | Payment Matching, History | High |
| Reports | يحلل البيانات المالية | Filters, Categories, Historical Analysis | Medium |
| Budgets | يخطط للمصاريف | Expected vs Actual Expenses | Low |
| Goals | يخصص أموالاً لأهداف | Allocated Funds, Linked Accounts | Medium |
| Portfolio | يتابع الاستثمارات | Holdings, Quantity, Market Value | Critical |
| Settings | يضبط إعدادات التطبيق | Currency, Family, Data Providers — verify | High |

## 2. Dashboard — الصفحة الرئيسية

| Feature | Description | Relation to Zakat |
|---|---|---|
| Net Worth | صافي الثروة: الممتلكات ناقص الديون | مرجع وليس الوعاء الزكوي |
| Assets | مجموع الممتلكات | تحديد الأصول المحتمل خضوعها للزكاة |
| Liabilities | مجموع الالتزامات | دراسة الديون القابلة للخصم |
| Historical Chart | تغير الثروة مع الوقت | دراسة التاريخ المالي، وليس إثبات الحول وحده |
| Cash Flow | حركة الأموال | فهم مصادر الأموال واستخداماتها |
| Income / Expenses | الدخل والمصاريف | متابعة الأموال المستفادة والمنفقة |
| Spending / Outflows | تحليل الأموال الخارجة | فهم التصنيفات والتحويلات؛ يحتاج التحقق من قواعد التقرير |
| Accounts | ملخص الحسابات | الوصول للأرصدة الفعلية |

**Critical: Net Worth ≠ Zakatable Wealth.** البيت والسيارة للاستخدام الشخصي عادةً لا تدخل قيمتهما في الزكاة، رغم دخولهما في صافي الثروة.

مثال: نقد $10,000 + ذهب استثماري $5,000 + أسهم تجارة $10,000 + سيارة شخصية $20,000 + بيت شخصي $150,000 = أصول $195,000. مع ديون $3,000 يصبح صافي الثروة $192,000، لكن الأصول المحتمل خضوعها للزكاة $25,000 قبل الخصومات والشروط.

## 3. Accounts — الحسابات

المصدر الأساسي للأرصدة والممتلكات والديون.

| Asset type | Description | Zakat relation |
|---|---|---|
| Cash | نقد، بنوك، توفير، محافظ إلكترونية | زكاة النقود عند تحقق الشروط |
| Investment | أسهم وصناديق واستثمارات | يعتمد على طبيعة الاستثمار والغرض منه |
| Crypto | أصول رقمية | يحتاج منهجاً فقهياً وتقييماً |
| Property | عقارات وأراضٍ | يختلف الشخصي عن التجارة والتأجير |
| Vehicle | مركبات | الشخصي مختلف عن المعد للبيع |
| Other Asset | أصول أخرى كالذهب والفضة | يحتاج تصنيفاً وبيانات إضافية |
| Credit Card | دين البطاقة | دراسة المستحق المتبقي |
| Loan / Mortgage | قرض أو تمويل عقاري | دراسة الدين والأقساط حسب المنهج |
| Other Liability | التزامات أخرى | تحديد طبيعتها وقابليتها للخصم |

### Available or candidate account data

Account ID, Name, Type, Subtype, Balance, Currency, Opening Balance, Historical Balances, Ownership (verify). تستخدم لتحديد مصدر المال وتقييمه وربطه بالتاريخ ومنع التكرار. يجب التحقق من الحقول الفعلية ودقة التاريخ.

### Missing or unverified data

Zakat Eligibility, Asset Purpose, Ownership Percentage, Accessibility, Acquisition Date, Gold/Silver Weight and Purity, Deductible Debt.

**Critical:** Account Type alone is not enough. العقار الشخصي عادةً غير زكوي في قيمته؛ العقار المعد للبيع قد يكون عروض تجارة؛ العقار المؤجر يحتاج دراسة العائد النقدي. الحلي الشخصية تختلف أحكامها حسب المذهب، والذهب الاستثماري يحتاج تحقق الشروط.

## 4. Transactions — المعاملات المالية

سجل حركة الأموال وتواريخها؛ أساس دراسة الحول والمال المستفاد.

| Type | Effect | Zakat relevance |
|---|---|---|
| Income | زيادة الرصيد | اكتساب أموال |
| Expense | انخفاض النقد | متابعة الأموال المنفقة |
| Transfer | انتقال المال بين الحسابات | ليس مالاً جديداً بحد ذاته |
| Debt Payment | انخفاض النقد والدين بحسب الدفعة | منع خصم الدين المسدد |
| Investment Transaction | تغير شكل المال أو قيمته | تتبع الشراء والبيع والعوائد |

### Transaction Details — observed interface

| Field / feature | Description and Zakat relation |
|---|---|
| Name | وصف المعاملة؛ لا يكفي لتحديد الحكم |
| Date | تاريخ الحركة؛ مهم للحول |
| Type | دخل أو مصروف؛ اتجاه الحركة |
| Amount / Currency | المبلغ والعملة؛ تقييم الأموال |
| Account | ربط المعاملة بالحساب |
| Category | تصنيف الحركة؛ يمكن اقتراح Zakat Payment |
| Merchant / Tags / Notes | معلومات تنظيمية وتوثيق إضافي، لا تكفي وحدها للحكم |
| Attachments | مستندات وصور وPDF؛ حتى 10 ملفات، 10MB لكل ملف حسب الواجهة |
| Protected from Sync / Locked Fields | حماية تعديلات اليوزر من المزامنة؛ تحقق من حماية الحقول الجديدة |
| Allow sync to update | السماح للمزامنة بتحديث الحقول المحمية |
| Exclude | استثناء من الميزانية والتقارير، وليس استثناء زكوياً تلقائياً |
| One-time Expense | مصروف استثنائي؛ لا يغير الحكم بذاته |
| Split Transaction | توزيع المعاملة على مبالغ وتصنيفات؛ منع احتساب الأصل والأجزاء مرتين |
| Transfer or Debt Payment / Open matcher | ربط المعاملات المتقابلة بين الحسابات |
| Recurring Transaction | متابعة نمط متكرر؛ الواجهة تذكر حساب تفاوت المبلغ من آخر 6 أشهر، والصيغة تحتاج تحققاً |
| Create a Bill | إنشاء التزام مرتبط؛ تحقق من حقول الربط |
| Delete Transaction | حذف نهائي يؤثر على الأرصدة التاريخية حسب تحذير الواجهة |

### Search and filters

البحث والتصفية حسب الحساب والتاريخ والتصنيف وغيرها، بحسب الخيارات الفعلية. الفلترة تغيّر العرض لا البيانات. اختبر Bulk Actions وCSV Import وRules إن ظهرت في النسخة.

### Critical cases

- Internal transfer: نقل $4,000 من Checking رصيده $10,000 إلى Savings رصيده صفر ينتج $6,000 و$4,000؛ الإجمالي يبقى $10,000. لا تعِد بداية الحول لمجرد نقل نفس المال.
- Debt payment: تسديد $760 من أصل دين $1,000 يخفض الدين إلى $240 والنقد بمقدار $760؛ لا تخصم الدفعة مرة أخرى.
- Historical balances: مثال نصاب افتراضي $8,000؛ رصيد يناير $2,000، فبراير $5,000، مارس $10,000، أبريل $7,000. تأثير النزول تحت النصاب يختلف حسب المذهب، والنصاب النقدي قد يتغير مع الأسعار.
- تعديل أو حذف أو استيراد معاملة قديمة قد يغير الحساب التاريخي؛ يلزم إعادة تقييم النتائج مع الاحتفاظ بسجل الحسابات السابقة.
- Future-dated transactions: المعاملة Sapphire Payment بقيمة $760 وتاريخ 5 يناير 2027 كانت مستقبليّة في يوم البحث (4 ديسمبر 2026). يجب عدم اعتبار المال المتوقع مستلماً فعلياً قبل تاريخ التقييم.

## 5. Bills — الفواتير والالتزامات

Bills تتبع ما هو مطلوب أو متوقع دفعه؛ Transactions تتبع حركة الدفع؛ Accounts تتبع الرصيد والدين.

### Observed example: Coffee Shop

| Field | Value | Zakat relevance |
|---|---|---|
| Bill name | Coffee Shop | طبيعة الالتزام |
| Amount | $8.75 | قيمة الالتزام |
| Paid | $0.00 | المبلغ المسدد |
| Remaining | $8.75 | المبلغ غير المسدد |
| Due Date | Jan 04, 2027 | تاريخ الاستحقاق |
| Frequency | Monthly on the 4th | تكرار الالتزام |
| Account | Apple Cash | ربط بالحساب |
| Find payment | Matching | منع تكرار تسجيل الدفعة |
| Add link | Payment-related URL | أهمية منخفضة للحساب |
| How this bill is matched | Name, amount, schedule, account displayed | شروط المطابقة الدقيقة تحتاج تحققاً |
| Last 12 months | Historical chart | متابعة التاريخ؛ القيم الفعلية لم تظهر في النص |
| Coming up | Jan 4, Feb 4, Mar 4 — ~$8.75 each | توقعات لا ديون مؤكدة |

المبلغ المتوقع لثلاثة أشهر $26.25 ولسنة $105 إذا بقي ثابتاً. علامة ~ تعني أن المبلغ تقريبي.

### Additional concepts to verify

Bill series vs individual occurrences، paid/unpaid/overdue/partially paid، installments، subscriptions، calendar، income plans، auto-pay، price history، تعديل وحذف الفواتير. لا تفترض أن كل هذه الخيارات متاحة في نسخة الهاكاثون.

**Critical: Bills ≠ Debts.** مصروف قهوة أو اشتراك مستقبلي ليس بالضرورة ديناً قائماً. فاتورة قائمة غير مدفوعة تحتاج تحققاً من الاستحقاق. الدين القائم يخضع لقواعد المذهب.

**Double deduction:** قرض $10,000 وقسط $300 ومعاملة دفع $300 قد تكون مرتبطة بنفس الالتزام. لا تخصم القرض والقسط كدينين مستقلين، ولا تخصم المبلغ المسدد مرة ثانية. تحقق من أثر مطابقة الفاتورة على الرصيد قبل التنفيذ.

## 6. Reports — التقارير المالية

| Feature | Description | Relation to Zakat |
|---|---|---|
| Date Range | تحديد فترة التحليل | تصميم فترة دراسة الحول |
| Income Statement | الدخل والمصاريف والفائض | فهم التدفقات لا الوعاء الزكوي |
| Income Categories | مصادر الدخل | المال المستفاد |
| Expense Categories | أنواع المصاريف | تحليل حركة المال |
| Monthly Breakdown | تجميع شهري | فهم التغير الزمني |
| Category Trends | تغير التصنيفات عبر الوقت | نموذج لرسومات الزكاة |
| Biggest Expenses | أكبر المصاريف الفردية | أهمية محدودة |
| Filters | تصفية الحسابات والتواريخ والتصنيفات | تحديد نطاق الحساب |
| Print Report | طباعة التقرير إن توفرت | نموذج لتقرير زكاة قابل للاحتفاظ |

Net Income = Income − Expenses. Savings Rate = Net Income / Income × 100 عند دخل موجب.

مثال: رصيد افتتاحي $10,000، دخل $3,000، مصروف $2,100. الفائض الشهري $900 بينما الرصيد الحقيقي $10,900. الزكاة ليست مجرد نسبة من الفائض الشهري.

**Critical:** التقارير قد تستثني المعاملات التي تحمل Exclude أو One-time Expense، وقد تعالج التحويلات والاستثمارات بقواعد خاصة. لا تستخدم مجاميع التقارير مباشرة كمصدر نهائي للزكاة. يمكن إعادة استخدام الفلاتر والرسومات وتصميم التقارير لعرض تفسير الحساب.

## 7. Plans — Budgets & Goals

### Budgets

| Field | Description |
|---|---|
| Expected Income | الدخل المتوقع |
| Budgeted Amount | خطة الصرف |
| Actual Spending | المصاريف المسجلة |
| Remaining Budget | المتبقي من الخطة |
| Over Budget | تجاوز الحد |
| Rollover | ترحيل المتبقي للشهر التالي |
| Personal / Family | ميزانية شخصية أو عائلية |

المتبقي من الميزانية ليس بالضرورة رصيداً بنكياً؛ وترحيل الميزانية لا ينشئ مالاً جديداً. الميزانية العائلية لا تثبت الملكية الفردية.

### Goals

Goal Name, Target Amount, Allocated/Funded Amount, Remaining, Progress, Target Date, Linked Accounts. هذه بيانات تخطيط وليست بالضرورة أصولاً مستقلة. تحقق من آلية التخصيص في النسخة.

مثال: حساب بنكي $20,000، مخصص منه $12,000 لبيت و$5,000 للطوارئ، والمتاح غير المخصص $3,000. إذا كان كامل النقد مؤهلاً للزكاة، فإن 2.5% منه $500، وليس $75 على غير المخصص فقط. لا تضف مبالغ Goals فوق رصيد الحساب، ولا تستثنها تلقائياً.

Emergency Fund: هدف احتياطي قد يحسب بعدد أشهر المصروف (مثلاً $1,500 × 6 = $9,000). هذا هدف وليس رصيداً مملوكاً بالضرورة.

### Proposed Zakat Goal

| Status | Meaning |
|---|---|
| Estimated | زكاة متوقعة |
| Due | زكاة مستحقة |
| Reserved | مبلغ مخصص للدفع |
| Paid | زكاة مدفوعة فعلياً |
| Remaining | مستحق غير مدفوع |

**Critical:** Reserved Zakat is not Paid Zakat.

## 8. Portfolio — المحفظة الاستثمارية

مصدر تفاصيل الاستثمارات داخل الحسابات. بعض ميزات الأداء قد تكون تجريبية أو ضمن خطة التطوير وليست متاحة في النسخة الحالية.

| Field | Description | Zakat relation |
|---|---|---|
| Security / Ticker | الأصل ورمزه | تحديد نوع الاستثمار |
| Quantity | عدد الوحدات | الكمية المملوكة |
| Current Price | سعر الوحدة | تقييم الأصل بتاريخ الحساب |
| Market Value | الكمية × السعر | أساس محتمل للحساب |
| Currency | العملة | توحيد القيم |
| Cost Basis / Average Cost | تكلفة الشراء ومتوسطها | فهم التكلفة والتاريخ |
| Unrealized Gain/Loss | القيمة السوقية ناقص التكلفة | تغير القيمة دون بيع |
| Realized Gain/Loss | الربح أو الخسارة عند البيع | متابعة نتائج البيع |
| Weight | قيمة الاستثمار / إجمالي المحفظة | توزيع الأصول |
| Account / Consolidated Holdings | تجميع الأصل عبر الحسابات | منع التكرار والحفاظ على الملكية |
| Cash Balance | النقد داخل حساب الاستثمار | فصل النقد عن الاستثمارات |

### Example: valuation

شراء 10 أسهم بسعر $100 و10 بسعر $150 يعطي Cost Basis $2,500 ومتوسط $125 للسهم. عند سعر $200 تصبح Market Value $4,000 وUnrealized Gain $1,500. الزكاة ليست على الربح فقط؛ عند اعتماد القيمة السوقية يجب تقييم كامل الجزء الزكوي بتاريخ الاستحقاق.

### Investment transactions

| Transaction | Relation to Zakat |
|---|---|
| Buy / Sell | تاريخ الملكية وتغير شكل المال |
| Contribution / Withdrawal | تدفقات النقد |
| Dividend | توزيعات الأرباح وتاريخ اكتسابها |
| Reinvestment | إعادة استثمار العوائد دون تكرار |
| Interest | معالجة فقهية منفصلة |
| Fees / Sweep In / Sweep Out | تغير القيمة والسيولة |

شراء أسهم بقيمة $2,000 من نقد $5,000 داخل الحساب يترك $3,000 نقداً و$2,000 استثمارات؛ الإجمالي $5,000 قبل الرسوم وتغير السعر.

### Critical cases

- Investment account $15,000 = Cash $3,000 + Holdings $12,000. جمع الحساب مع Holdings يعطي $27,000 خطأً.
- Trading vs long-term investment: الغرض من الاستثمار قد يغيّر طريقة الحساب. لا يكفي Ticker أو Market Value وحده؛ قد نحتاج الجزء الزكوي من الشركة أو منهجاً معتمداً آخر.
- Retirement accounts: تحقق من الملكية وإمكانية التصرف.
- Portfolio performance: ارتفاع القيمة بعد إيداع جديد ليس كله ربحاً. TWR وMWR وVolatility وDrawdown مفاهيم أداء وليست قواعد زكوية، وتوفرها يحتاج تحققاً.
- Data quality: السعر القديم أو المفقود، Cost Basis الناقص، التاريخ غير المكتمل، ومشاكل المزامنة يجب إظهارها كتحذيرات، لا تحويلها إلى صفر. تحقق من مصادر التكلفة اليدوية والمحسوبة والمستوردة وأولويتها في الكود.

## 9. Existing vs Missing Zakat Data

| Data | Source | Status |
|---|---|---|
| Cash / asset / liability balances | Accounts | Existing concept; verify fields |
| Asset types and currency | Accounts / Transactions | Existing |
| Transaction dates and amounts | Transactions | Observed |
| Transfer and debt payment matching | Transactions | Observed controls; verify behavior |
| Historical balances | Accounts / Transactions | Supported by UI warning; verify completeness |
| Bill dates, paid and remaining | Bills | Observed |
| Investment holdings and prices | Portfolio / Accounts | Verify actual availability and price dates |
| Ownership share | Accounts / Family | Unverified |
| Historical FX rates | Financial data services | Unverified |

### Proposed additional fields

| Field | Purpose |
|---|---|
| Madhhab / rule version | المنهج الفقهي وإصداره |
| Nisab Standard / Price / Date | معيار النصاب وقيمته وتاريخ التقييم |
| Hawl Start / Due Date | بداية الحول والاستحقاق وفق القواعد |
| Asset Eligibility / Purpose | تصنيف المال وغرضه |
| Ownership Share / Accessibility | حصة المالك وإمكانية التصرف |
| Gold & Silver Weight / Purity | تقييم المعادن |
| Deductible Debt / Due schedule | تحديد الخصم المسموح |
| Investment Method / Zakatable Portion | طريقة زكاة الاستثمارات |
| Last Zakat Payment / Payment History | متابعة المدفوعات |
| Calculation Snapshot / Explanation | حفظ المدخلات والأسعار والقواعد وتفسير النتيجة |

هذه متطلبات مقترحة وليست Database Schema نهائياً. يجب تحديد دعم عروض التجارة والزروع والثمار والأنعام كأنواع مستقلة بالتنسيق مع البحث الفقهي، وعدم افتراض معدل 2.5% أو الحول لكل الأنواع.

## 10. Critical Rules — Must Read Before Coding

1. Net Worth is not Zakatable Wealth.
2. Account Type alone is not sufficient.
3. Internal transfers are not new wealth and do not by themselves restart Hawl.
4. Do not double-count investment account balances and holdings.
5. Bills are not automatically existing or deductible debts.
6. Do not deduct the same loan, installment or settled payment twice.
7. Allocated funds are still potentially zakatable owned funds.
8. Report exclusions do not automatically exclude money from Zakat.
9. Income and monthly surplus are not accumulated wealth.
10. Historical edits and imports may require recalculation.
11. Normalize currencies with appropriate dated exchange rates.
12. Investment purpose matters; market value and profit are different.
13. Family wealth does not establish individual ownership.
14. Reserved Zakat is not paid Zakat.
15. Missing data must not be treated as zero.
16. Nisab, Hawl, debt deductions and asset rules depend on the approved methodology; use lunar dates where required.
17. Future transactions are not proof of current ownership or payment.
18. Avoid double-counting split transactions, dividends and reinvestments.
19. Keep a traceable calculation snapshot; distinguish recalculation from a previously recorded assessment or payment.

## 11. Proposed Calculation Flow

1. Collect Accounts, Transactions, Portfolio and relevant Bills.
2. Classify assets by type and purpose.
3. Verify individual ownership and accessibility.
4. Value assets as of the assessment date and normalize currencies.
5. Remove duplications between balances, holdings, transfers and goals.
6. Determine eligible debt deductions according to the approved rules.
7. Check Nisab for the relevant asset group.
8. Check Hawl where required, applying the selected methodology.
9. Calculate Zakat using the appropriate rule and rate per asset type.
10. Generate an explainable report showing included/excluded assets, assumptions and missing data.
11. Track actual payments and remaining assessed Zakat.

## 12. Complete Illustrative Example

| Item | Amount (USD) |
|---|---:|
| Cash | 10,000 |
| Investment gold | 5,000 |
| Trading stocks | 10,000 |
| Personal car | 20,000 |
| Personal house | 150,000 |
| Total assets | 195,000 |
| Total liabilities | 3,000 |
| Net Worth | 192,000 |
| Potentially zakatable assets | 25,000 |
| Assumed eligible debt deduction | 1,000 |
| Net zakatable wealth | 24,000 |
| Assumed Nisab | 8,000 |
| Illustrative Zakat at 2.5% | **600** |

Assumptions: all relevant ownership, Nisab and lunar Hawl requirements satisfied, aggregation and debt deduction permitted under the chosen method. Nisab is hypothetical, not a current market quote. This example is not a universal calculation rule or religious ruling.

## 13. Proposed Zakat Page

- Annual overview: estimated/due Zakat, qualifying wealth, Nisab, paid and remaining.
- Breakdown: cash, gold, investments and eligible debt deductions, with explanation of included and excluded assets.
- Review Asset Eligibility and ownership/purpose fields.
- Hawl tracking according to the selected method.
- Zakat history, calculation snapshots and linked payments.
- Warnings for missing data, stale prices and incomplete history.
- Optional goal, reminders and printable report.

Illustrative display: assessed $600, paid $200, remaining $400 (33.3% paid). This is a proposed UI, not an existing Sure feature.

## 14. Proposed Hackathon Priorities

| Priority | Scope |
|---|---|
| P0 — Essential MVP | Read balances; classify assets; ownership; normalize currencies; approved Nisab/Hawl/rules; eligible debts; calculate and explain results; prevent duplication; flag missing data |
| P1 — Improvements | Historical Hawl tracking, investment details, metal valuation, payment matching, assessment history, recalculation after changes |
| P2 — Optional | Zakat goal, reminders/calendar, printable report, advanced charts, classification suggestions, family management |

If historical data is insufficient for automatic Hawl determination in MVP, require user confirmation or mark the result incomplete. Do not silently assume Hawl is satisfied. Priorities are recommendations, not final hackathon scope.

## 15. Stage 1 Verification Checklist

### Application understanding

- [ ] Dashboard
- [ ] Accounts and account types / account details
- [ ] Transactions and transaction details
- [ ] Bills and bill details
- [ ] Reports
- [ ] Plans: Budgets and Goals
- [ ] Portfolio
- [ ] Settings: base currency, family ownership, providers and date preferences

### Practical testing

- [ ] Create different asset and liability account types; record exact fields.
- [ ] Add Income and Expense; compare balances.
- [ ] Create internal Transfer; verify total wealth is unchanged.
- [ ] Edit and delete a test transaction; compare historical balances.
- [ ] Add backdated and future-dated transactions; check as-of behavior.
- [ ] Test split transactions and report exclusions.
- [ ] Test debt payment matching and bill matching; check for duplicate deductions.
- [ ] Test partial payments if available; verify remaining amount.
- [ ] Test goal allocation and removal; verify actual account balance.
- [ ] Test investment Buy/Sell, cash/holdings split and historical prices.
- [ ] Verify exchange rates and data-provider behavior.
- [ ] Verify ownership data, family accounts and sync protection.

### Deliverables

- [ ] Document existing financial data and exact UI fields.
- [ ] Identify missing Zakat-specific data.
- [ ] Document duplicate-counting risks and test results.
- [ ] Share this research with the Islamic rules and technical partners.
- [ ] Agree on supported asset types, calculation methods and MVP scope before coding.

Unchecked boxes intentionally indicate that completion was not independently verified.

## 16. Final Handoff

**Most important sources:** Accounts (owned wealth and debts), Transactions (history and movements), Portfolio (investment details), Bills (obligations and due dates). Dashboard, Reports and Plans primarily provide patterns for presenting, explaining and planning Zakat.

Partner 1 supplies the product and data understanding; Partner 2 supplies approved Islamic rules per asset type and methodology; Partner 3 verifies storage models, services, integration points and edge cases. Stage 2 should combine these results into agreed requirements, data contracts, user flow and test cases before implementation.

## References

- [Hackathon repository](https://github.com/souadquzmar/sure)
- [Sure Live Demo](https://app.sure.am/)
- [Official Sure repository](https://github.com/we-promise/sure)
- [Onboarding guide](https://github.com/we-promise/sure/blob/main/docs/onboarding/guide.md)
- [Official releases](https://github.com/we-promise/sure/releases)
- [Transactions documentation](https://github.com/we-promise/sure/blob/main/docs/api/transactions.md)
- [Portfolio development plan](https://github.com/we-promise/sure/issues/4748)

## Research limitations

This Markdown handoff consolidates the preceding conversation, including the supplied Transaction Details and Coffee Shop Bill Details text. Other features are described from prior research and examples; they were not independently reverified for this file. Confirm exact UI fields, historical balances, currency rates, account ownership, matching algorithms, investment storage and Settings against the hackathon repository. Examples, proposed fields, UI and priorities are illustrative decisions, not finalized religious or technical requirements. Interactive examples from the chat have been converted to static Markdown tables and text for portability.
