# GameMarket backend (Supabase)

Project `bbfjacbexevmnirzauhj`. Applied with the Supabase connector; these files are the record.

- `001_gamemarket_core.sql`: accounts, wallets, listings, escrow orders, row level security, API functions, verified stock
- `002_lock_rls_auto_enable.sql`: security-advisor fix
- `003_gm_coins.sql`: GM Coins, the site currency (100 GMC = $1)
- `test_flow.sql`: end-to-end test as two users (rolls itself back)

## How it works
- **GM Coins (GMC)**: every price, balance and fee is in whole GM Coins. 100 GMC = $1. Coins bought in packs can only be spent; coins earned from sales (the wallet's `earned` amount) can also be cashed out.
- **Sign up / log in**: Supabase Auth (email + password). A trigger creates each new user's profile and an empty wallet.
- **Reading**: pages read their own wallet, transactions, orders and listings straight from the REST API; RLS only returns the signed-in user's rows. Anyone can read live listings and usernames.
- **Writing**: money never moves from the browser. Every change goes through one API function that checks who is calling:

| Function (`POST /rest/v1/rpc/...`) | Who | What |
|---|---|---|
| `username_available(name)` | anyone | sign-up check |
| `buy_coins(usd)` | signed in | coin pack: $5 = 500, $10 = 1,050, $25 = 2,700, $50 = 5,500 GMC (demo: no card charged) |
| `cash_out(coins, method)` | signed in | earned coins only, min 1,000 GMC ($10), method paypal / bank / crypto |
| `create_listing(game, region, title, rank, skins, descr, price)` | signed in | clean listings go live, flagged words wait for review |
| `remove_listing(id)` | the seller | only while in review or live |
| `buy_listing(id)` | signed in | pays into escrow; GameMarket stock is delivered instantly |
| `mark_delivered(id)` | the seller | escrow step 2 |
| `confirm_delivery(id)` | the buyer | releases the coins to the seller, minus the 5% fee; they count as earned |
| `open_dispute(id)` | buyer or seller | freezes the order for support |

The privileged code lives in the `private` schema (not exposed); the `public` functions are thin wrappers, as the Supabase agent skills recommend.

## Not covered here
- Email confirmation is on by default in Supabase Auth. To skip it while testing, turn off "Confirm email" in the Supabase dashboard's Authentication settings for the Email provider. In the Authentication URL settings, set the Site URL and Redirect URLs to where the pages are hosted, so confirmation and reset links come back to `login.html`.
- Supabase's built-in email sender is rate-limited; add your own SMTP for real users.
- Coin packs and cash outs are demo only: no card is charged and no money is sent. Connecting a real payment provider is the next step.
