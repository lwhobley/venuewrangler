# features/inventory

Restaurant Inventory V2, implemented within the existing `/inventory` route and active-venue architecture.

- `domain/inventory_item.dart` — the existing item model, extended with classification, size, count unit and active status.
- `domain/inventory_v2.dart` — location stock, taxonomy, counts, history, matching and exact decimal valuation.
- `data/inventory_repository.dart` — `InventoryRepository` interface + Supabase
  implementation. Metadata uses scoped tables; stock actions and count submissions use checked, transactional Supabase RPCs. Item removal archives instead of deleting history.
- `application/inventory_providers.dart` — session-aware snapshot, count-line and history providers; active-venue checks before form submission.
- `presentation/` — dashboard/browser/replenishment, item/location setup, inline counts, taxonomy/area management, action forms and human-reviewed AI receiving/count-sheet import.

## Counting bottles by photo

Drinks counted one bottle at a time (not by the case, keg, pound and so on) can be counted as sealed
bottles plus the level of each open one, from the physical count screen.

- `domain/bottle_count.dart` — `BottleCount`/`OpenBottle`, the exact total, and which rows qualify.
- `application/bottle_photo.dart` — takes a photo, strips its metadata, turns it upright and shrinks it.
- `presentation/bottle_photo_screen.dart` — shows the photo with a line where the liquid was seen.
  The person confirms or corrects the level and product; an unclear photo suggests nothing.
- `presentation/bottle_count_screen.dart` — sealed and open bottles for one row, saved as soon as it is used.

The reading is the `bottle_photo` task of the `ai-assistant` Edge Function. The model reports positions in
the photo; `supabase/functions/ai-assistant/bottle.ts` turns them into a percentage using one generic bottle
shape, so unusual bottles read less accurately. Photos are not stored. The total stays in
`inventory_count_items.counted_quantity`, and `bottle_detail` (migration `20261225140000`) keeps the breakdown
with the suggested and confirmed level of every bottle. To see how good the readings are:

```sql
select count(*) as photos,
       count(b ->> 'suggested') as with_suggestion,
       round(avg(abs((b ->> 'percent')::int - (b ->> 'suggested')::int)), 1) as average_correction
from public.inventory_count_items, jsonb_array_elements(bottle_detail -> 'open') b
where b ->> 'source' = 'photo';
```

A small correction only shows that people agreed with the reading. Weigh a sample of bottles to measure
real accuracy.

Apply `supabase/migrations/20261007200621_restaurant_inventory_v2.sql` before releasing this client. It builds on `20261002175142_inventory_schema.sql`; legacy names, units, quantities, costs and venue ownership survive.

See `docs/inventory-v2.md` for the schema, permission matrix, tests, migration behavior and deployment order.
