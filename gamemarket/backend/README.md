# GameMarket backend (Supabase)

Project `bbfjacbexevmnirzauhj`. Applied with the Supabase connector; these files are the record.

- `001_gamemarket_core.sql`: accounts, wallets, listings, escrow orders, row level security, API functions, verified stock
- `002_lock_rls_auto_enable.sql`: security-advisor fix
- `test_flow.sql`: end-to-end test as two users (rolls itself back)

## How it works
- **Sign up / log in**: Supabase Auth (email + password). A trigger creates each new user's profile and a $0 wallet.
- **Reading**: pages read their own wallet, transactions, orders and listings straight from the REST API; RLS only returns the signed-in user's rows. Anyone can read live listings and usernames.
- **Writing**: money never moves from the browser. Every change goes through one API function that checks who is calling:

| Function (`POST /rest/v1/rpc/...`) | Who | What |
|---|---|---|
| `username_available(name)` | anyone | sign-up check |
| `add_funds(amount)` | signed in | demo credit, $5–$500, wallet cap $10,000 |
| `request_withdrawal(amount, method)` | signed in | min $10, method paypal / bank / crypto |
| `create_listing(game, region, title, rank, skins, descr, price)` | signed in | clean listings go live, flagged words wait for review |
| `remove_listing(id)` | the seller | only while in review or live |
| `buy_listing(id)` | signed in | pays into escrow; GameMarket stock is delivered instantly |
| `mark_delivered(id)` | the seller | escrow step 2 |
| `confirm_delivery(id)` | the buyer | releases the money to the seller, minus the 5% fee |
| `open_dispute(id)` | buyer or seller | freezes the order for support |

The privileged code lives in the `private` schema (not exposed); the `public` functions are thin wrappers, as the Supabase agent skills recommend.

## Not covered here
- Email confirmation is on by default in Supabase Auth. To skip it while testing, turn off "Confirm email" in the Supabase dashboard's Authentication settings for the Email provider. In the Authentication URL settings, set the Site URL and Redirect URLs to where the pages are hosted, so confirmation and reset links come back to `login.html`.
- Supabase's built-in email sender is rate-limited; add your own SMTP for real users.
- Payments are demo credit only; no real money moves.
