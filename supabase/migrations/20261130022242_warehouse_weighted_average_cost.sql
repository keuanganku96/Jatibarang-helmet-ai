-- Maintain weighted-average inventory cost per warehouse.
-- products.cost_price remains the catalog's latest/default cost; HPP is taken
-- from inventory.average_cost and snapshotted into sale_items.unit_cost.
-- Existing stock is initialized from the currently stored product cost because
-- the live tenant currently has one active warehouse and no purchase movements.

BEGIN;

ALTER TABLE public.inventory
  ADD COLUMN IF NOT EXISTS average_cost numeric(14,2);

UPDATE public.inventory i
SET average_cost = COALESCE(p.cost_price, 0)
FROM public.products p
WHERE p.id = i.product_id
  AND p.business_id = i.business_id
  AND i.average_cost IS NULL;

ALTER TABLE public.inventory
  ALTER COLUMN average_cost SET DEFAULT 0,
  ALTER COLUMN average_cost SET NOT NULL;

DO $constraint$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.inventory'::regclass
      AND conname = 'inventory_average_cost_nonnegative'
  ) THEN
    ALTER TABLE public.inventory
      ADD CONSTRAINT inventory_average_cost_nonnegative
      CHECK (average_cost >= 0);
  END IF;
END;
$constraint$;

COMMENT ON COLUMN public.inventory.average_cost IS
  'Moving weighted-average unit cost for this product in this warehouse. Used for future HPP snapshots; products.cost_price is only the catalog default/latest cost.';

CREATE OR REPLACE FUNCTION private.smartpos_apply_inventory_average_cost()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_inventory public.inventory%rowtype;
  v_incoming_cost numeric(14,2);
  v_source_warehouse_id uuid;
  v_sale_id uuid;
  v_old_quantity numeric(14,3);
  v_new_quantity numeric(14,3);
  v_new_average_cost numeric(14,2);
BEGIN
  IF NEW.movement_type = 'sale' AND NEW.reference_type = 'sale' THEN
    IF NEW.quantity_change >= 0 THEN
      RAISE EXCEPTION 'Pergerakan penjualan harus mengurangi stok.';
    END IF;

    SELECT i.average_cost INTO v_incoming_cost
    FROM public.inventory i
    WHERE i.business_id = NEW.business_id
      AND i.product_id = NEW.product_id
      AND i.warehouse_id = NEW.warehouse_id
    FOR SHARE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Saldo biaya persediaan gudang tidak ditemukan untuk penjualan.';
    END IF;

    UPDATE public.sale_items si
    SET unit_cost = v_incoming_cost
    WHERE si.business_id = NEW.business_id
      AND si.sale_id = NEW.reference_id
      AND si.product_id = NEW.product_id;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Snapshot HPP penjualan tidak ditemukan untuk pergerakan stok.';
    END IF;

    RETURN NEW;
  END IF;

  IF NEW.quantity_change <= 0 THEN
    RETURN NEW;
  END IF;

  SELECT i.* INTO v_inventory
  FROM public.inventory i
  WHERE i.business_id = NEW.business_id
    AND i.product_id = NEW.product_id
    AND i.warehouse_id = NEW.warehouse_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Saldo persediaan gudang tidak ditemukan untuk pergerakan biaya.';
  END IF;

  v_new_quantity := v_inventory.quantity;
  v_old_quantity := v_new_quantity - NEW.quantity_change;

  IF v_old_quantity < 0 OR v_new_quantity <= 0 THEN
    RAISE EXCEPTION 'Kuantitas persediaan tidak konsisten dengan pergerakan biaya.';
  END IF;

  CASE
    WHEN NEW.movement_type = 'opening'
      AND NEW.reference_type = 'product' THEN
      SELECT COALESCE(p.cost_price, 0) INTO v_incoming_cost
      FROM public.products p
      WHERE p.id = NEW.product_id
        AND p.business_id = NEW.business_id;

      IF NOT FOUND THEN
        RAISE EXCEPTION 'Produk pembukaan stok tidak ditemukan.';
      END IF;

    WHEN NEW.movement_type = 'purchase'
      AND NEW.reference_type = 'purchase' THEN
      SELECT (
        SUM(pi.quantity * pi.unit_cost)
        / NULLIF(SUM(pi.quantity), 0)
      )::numeric(14,2) INTO v_incoming_cost
      FROM public.purchase_items pi
      WHERE pi.business_id = NEW.business_id
        AND pi.purchase_id = NEW.reference_id
        AND pi.product_id = NEW.product_id;

      IF v_incoming_cost IS NULL THEN
        RAISE EXCEPTION 'Harga modal penerimaan tidak ditemukan pada detail pembelian.';
      END IF;

    WHEN NEW.movement_type = 'transfer_in'
      AND NEW.reference_type = 'stock_transfer' THEN
      SELECT st.from_warehouse_id INTO v_source_warehouse_id
      FROM public.stock_transfers st
      WHERE st.id = NEW.reference_id
        AND st.business_id = NEW.business_id
        AND st.to_warehouse_id = NEW.warehouse_id;

      IF NOT FOUND THEN
        RAISE EXCEPTION 'Gudang asal transfer tidak dapat diverifikasi.';
      END IF;

      SELECT i.average_cost INTO v_incoming_cost
      FROM public.inventory i
      WHERE i.business_id = NEW.business_id
        AND i.product_id = NEW.product_id
        AND i.warehouse_id = v_source_warehouse_id
      FOR SHARE;

      IF NOT FOUND THEN
        RAISE EXCEPTION 'HPP gudang asal transfer tidak ditemukan.';
      END IF;

    WHEN NEW.movement_type = 'return'
      AND NEW.reference_type = 'sale_return' THEN
      SELECT sr.sale_id INTO v_sale_id
      FROM public.sale_returns sr
      WHERE sr.id = NEW.reference_id
        AND sr.business_id = NEW.business_id;

      IF NOT FOUND THEN
        RAISE EXCEPTION 'Transaksi asal retur penjualan tidak ditemukan.';
      END IF;

      SELECT (
        SUM(si.quantity * si.unit_cost)
        / NULLIF(SUM(si.quantity), 0)
      )::numeric(14,2) INTO v_incoming_cost
      FROM public.sale_items si
      WHERE si.business_id = NEW.business_id
        AND si.sale_id = v_sale_id
        AND si.product_id = NEW.product_id
        AND si.unit_cost IS NOT NULL;

      IF v_incoming_cost IS NULL THEN
        v_incoming_cost := v_inventory.average_cost;
      END IF;

    WHEN NEW.movement_type = 'adjustment' THEN
      IF v_old_quantity > 0 THEN
        v_incoming_cost := v_inventory.average_cost;
      ELSE
        SELECT COALESCE(p.cost_price, 0) INTO v_incoming_cost
        FROM public.products p
        WHERE p.id = NEW.product_id
          AND p.business_id = NEW.business_id;

        IF NOT FOUND THEN
          RAISE EXCEPTION 'Produk penyesuaian stok tidak ditemukan.';
        END IF;
      END IF;

    ELSE
      RETURN NEW;
  END CASE;

  IF v_incoming_cost IS NULL OR v_incoming_cost < 0 THEN
    RAISE EXCEPTION 'Harga modal pergerakan stok tidak valid.';
  END IF;

  IF v_old_quantity = 0 THEN
    v_new_average_cost := v_incoming_cost;
  ELSE
    v_new_average_cost := ROUND(
      (
        (v_old_quantity * v_inventory.average_cost)
        + (NEW.quantity_change * v_incoming_cost)
      ) / v_new_quantity,
      2
    );
  END IF;

  UPDATE public.inventory
  SET average_cost = v_new_average_cost,
      updated_at = pg_catalog.now()
  WHERE id = v_inventory.id
    AND business_id = NEW.business_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Pembaruan HPP gudang tidak dapat dipastikan.';
  END IF;

  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION private.smartpos_apply_inventory_average_cost()
  FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS stock_movements_apply_inventory_average_cost
  ON public.stock_movements;

CREATE TRIGGER stock_movements_apply_inventory_average_cost
AFTER INSERT ON public.stock_movements
FOR EACH ROW
EXECUTE FUNCTION private.smartpos_apply_inventory_average_cost();

DO $verify$
DECLARE
  v_fn regprocedure := 'private.smartpos_apply_inventory_average_cost()'::regprocedure;
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name = 'inventory'
      AND column_name = 'average_cost'
      AND data_type = 'numeric'
      AND is_nullable = 'NO'
  ) THEN
    RAISE EXCEPTION 'Kolom average_cost belum siap.';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_trigger t
    JOIN pg_class c ON c.oid = t.tgrelid
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public'
      AND c.relname = 'stock_movements'
      AND t.tgname = 'stock_movements_apply_inventory_average_cost'
      AND NOT t.tgisinternal
  ) THEN
    RAISE EXCEPTION 'Trigger HPP pergerakan stok belum tersedia.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_proc p
    WHERE p.oid = v_fn
      AND p.prosecdef
      AND COALESCE(p.proconfig, ARRAY[]::text[]) @> ARRAY['search_path=""']::text[]
  ) THEN
    RAISE EXCEPTION 'Trigger function harus SECURITY DEFINER dengan search_path kosong.';
  END IF;

  IF has_function_privilege('anon', v_fn, 'EXECUTE')
     OR has_function_privilege('authenticated', v_fn, 'EXECUTE')
     OR has_function_privilege('service_role', v_fn, 'EXECUTE') THEN
    RAISE EXCEPTION 'Trigger function tidak boleh diekspos sebagai RPC.';
  END IF;
END;
$verify$;

COMMIT;