# SkillBari

SkillBari is being migrated from a browser-only prototype to a Supabase-backed marketplace. The repository currently contains only this README; the supplied `SkillBari (2).html` prototype is not present in the repository, so the existing UI has not yet been replaced or connected.

## Supabase foundation

1. Create/use a Supabase project and run [`supabase/schema.sql`](supabase/schema.sql) in its SQL Editor.
2. Configure Supabase Auth (email/password and the production redirect URLs).
3. Set the project URL and the supplied publishable key in the frontend environment/config. The publishable key is intended for browser use; **never put a `service_role` key in client code**. Row Level Security is enabled by the schema.
4. Sellers can enable `profiles.is_seller`, create services, and upload portfolio images to the public `portfolio` storage bucket under a folder named with their authenticated user UUID (for example, `<user-uuid>/<image-name>.webp`). Portfolio files are public showcase assets, not private order deliverables.
5. Create a review only after an order reaches `completed`. The database verifies the order and buyer and enforces one review per order.

Orders snapshot the live listing price and seller. `simulate_order_payment(order_uuid)` only changes an order to `paid_mock`; it does not charge or transfer funds. Never describe this flow as a real payment integration.

## Needed to finish the UI migration

The app source file must be committed to this repository (or its intended path identified) and the Supabase **project URL** is needed to wire up its client. The publishable key alone does not identify the Supabase endpoint. Once available, the prototype's in-memory `DB`/`Auth` layer and sample `T0`/seller data need to be replaced with calls to Supabase Auth, Postgres, and Storage.
