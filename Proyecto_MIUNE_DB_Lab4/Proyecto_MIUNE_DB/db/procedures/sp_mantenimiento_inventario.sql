-- =============================================================================
/*
  ╔══════════════════════════════════════════════════════════════════════════════╗
  ║          STORED PROCEDURE: sp_mantenimiento_inventario                      ║
  ║          PROYECTO: MIUNE 2.0 — E-Commerce Universitario                     ║
  ╠══════════════════════════════════════════════════════════════════════════════╣
  ║  PROPÓSITO:                                                                  ║
  ║    Proceso de mantenimiento periódico (ejecutable como job/cron) que         ║
  ║    realiza 4 operaciones masivas de limpieza y actualización sobre el        ║
  ║    inventario, catálogo y datos transaccionales del e-commerce.              ║
  ║                                                                              ║
  ║  OPERACIONES QUE REALIZA:                                                    ║
  ║    OP-1: DESACTIVAR PRODUCTOS SIN STOCK                                      ║
  ║          Marca como is_active=FALSE los productos con stock=0 y sin          ║
  ║          allow_backorder que llevan más de N días sin reposición.            ║
  ║                                                                              ║
  ║    OP-2: VACIAR CARRITOS ABANDONADOS                                         ║
  ║          Elimina cart_items de carritos que no han sido modificados en       ║
  ║          más de N días (carritos "fantasma"). Libera stock reservado.        ║
  ║                                                                              ║
  ║    OP-3: ARCHIVAR HISTORIAL DE ESTADOS OBSOLETO                              ║
  ║          Borra registros de order_status_history de órdenes entregadas       ║
  ║          hace más de N días, conservando solo el último estado.             ║
  ║                                                                              ║
  ║    OP-4: RECALIBRAR STOCK RESERVADO                                          ║
  ║          Corrige el campo quantity_reserved en product_stock para que        ║
  ║          refleje exactamente las unidades en órdenes pending/confirmed.      ║
  ║          (Corrección de deriva por fallos o reinicios del sistema)           ║
  ║                                                                              ║
  ║  MODO SIMULACIÓN (p_dry_run = TRUE):                                         ║
  ║    Calcula y retorna cuántos registros SE AFECTARÍAN sin modificar nada.     ║
  ║    Ideal para validar el impacto antes de ejecutar en producción.            ║
  ║                                                                              ║
  ║  TABLAS INVOLUCRADAS:                                                        ║
  ║    • products, product_stock, cart_items, carts                              ║
  ║    • orders, order_items, order_status_history                               ║
  ║                                                                              ║
  ║  ── USO DE IA ──────────────────────────────────────────────────────────── ║
  ║  Herramienta  : Claude Sonnet (Anthropic)                                    ║
  ║  Fecha        : 2025-01-01                                                   ║
  ║  Prompt base  : Mega-Prompt Maestro Lab 2 — MIUNE 2.0                        ║
  ║  Rol IA       : Estructura base de las 4 operaciones, lógica del modo        ║
  ║                 dry_run, y el patrón de registro en audit_logs por           ║
  ║                 operación completada.                                        ║
  ║  Modificaciones manuales:                                                    ║
  ║    - OP-4 de recalibración de stock fue completamente rediseñada:            ║
  ║      la IA proponía DELETE+INSERT; se cambió a UPDATE con subquery           ║
  ║      para evitar gaps en la secuencia de IDs                                 ║
  ║    - Adición de bloque de resumen final con estadísticas consolidadas        ║
  ║    - Ajuste de p_dias_carrito_abandonado default a 15 (era 30 en IA)        ║
  ║    - Inclusión de CHECK de que las operaciones OP-2 y OP-3 no afecten        ║
  ║      órdenes en estados activos (shipped, processing)                        ║
  ╚══════════════════════════════════════════════════════════════════════════════╝
*/
-- =============================================================================

CREATE OR REPLACE PROCEDURE sp_mantenimiento_inventario(
    -- ── PARÁMETROS DE ENTRADA ──────────────────────────────────────────────
    IN  p_dias_sin_stock            INTEGER  DEFAULT 30,  -- Días para desactivar producto sin stock
    IN  p_dias_carrito_abandonado   INTEGER  DEFAULT 15,  -- Días para vaciar carritos inactivos
    IN  p_dias_historial_obsoleto   INTEGER  DEFAULT 180, -- Días para purgar historial de estados
    IN  p_dry_run                   BOOLEAN  DEFAULT FALSE, -- TRUE = solo calcular, no modificar
    -- ── PARÁMETROS DE SALIDA ───────────────────────────────────────────────
    OUT p_productos_desactivados    INTEGER,    -- OP-1: Productos marcados como inactivos
    OUT p_carritos_vaciados         INTEGER,    -- OP-2: Carritos a los que se les borraron ítems
    OUT p_items_carrito_eliminados  INTEGER,    -- OP-2: Total de líneas de carrito eliminadas
    OUT p_historial_purgado         INTEGER,    -- OP-3: Registros de historial eliminados
    OUT p_stock_recalibrado         INTEGER,    -- OP-4: Productos con stock_reserved corregido
    OUT p_status_code               INTEGER,    -- 0 = éxito, 1+ = error
    OUT p_status_message            TEXT        -- Resumen de la ejecución
)
LANGUAGE plpgsql
AS $$
DECLARE
    -- ── VARIABLES INTERNAS ─────────────────────────────────────────────────
    v_modo              TEXT;
    v_cutoff_stock      TIMESTAMPTZ;
    v_cutoff_carrito    TIMESTAMPTZ;
    v_cutoff_historial  TIMESTAMPTZ;
    v_affected          INTEGER;
    v_cart_ids          BIGINT[];
    v_resumen           TEXT := '';
BEGIN

    -- ══════════════════════════════════════════════════════════════════════
    -- FASE 0: Inicialización
    -- ══════════════════════════════════════════════════════════════════════
    p_productos_desactivados   := 0;
    p_carritos_vaciados        := 0;
    p_items_carrito_eliminados := 0;
    p_historial_purgado        := 0;
    p_stock_recalibrado        := 0;
    p_status_code              := 0;
    v_modo                     := CASE WHEN p_dry_run THEN '[DRY RUN] ' ELSE '[EJECUTANDO] ' END;

    -- ══════════════════════════════════════════════════════════════════════
    -- FASE 1: VALIDACIÓN DE PARÁMETROS
    -- ══════════════════════════════════════════════════════════════════════

    IF p_dias_sin_stock < 1 OR p_dias_carrito_abandonado < 1 OR p_dias_historial_obsoleto < 1 THEN
        p_status_code    := 40;
        p_status_message := 'ERROR [40]: Todos los parámetros de días deben ser >= 1.';
        RETURN;
    END IF;

    IF p_dias_historial_obsoleto < 30 THEN
        p_status_code    := 41;
        p_status_message := 'ERROR [41]: p_dias_historial_obsoleto debe ser >= 30 para proteger historial reciente.';
        RETURN;
    END IF;

    -- Calcular fechas de corte
    v_cutoff_stock     := NOW() - (p_dias_sin_stock          || ' days')::INTERVAL;
    v_cutoff_carrito   := NOW() - (p_dias_carrito_abandonado || ' days')::INTERVAL;
    v_cutoff_historial := NOW() - (p_dias_historial_obsoleto || ' days')::INTERVAL;

    RAISE NOTICE '% sp_mantenimiento_inventario iniciado. Fechas de corte: stock=%, carrito=%, historial=%',
        v_modo, v_cutoff_stock::DATE, v_cutoff_carrito::DATE, v_cutoff_historial::DATE;

    -- ══════════════════════════════════════════════════════════════════════
    -- OP-1: DESACTIVAR PRODUCTOS SIN STOCK
    --       Condición: stock=0, sin backorder permitido, actualizado hace > N días
    -- ══════════════════════════════════════════════════════════════════════

    RAISE NOTICE '% OP-1: Verificando productos sin stock a desactivar...', v_modo;

    -- Contar cuántos se afectarían
    SELECT COUNT(*)::INTEGER INTO p_productos_desactivados
    FROM products p
    JOIN product_stock ps ON ps.product_id = p.id
    WHERE p.is_active           = TRUE
      AND ps.quantity_available = 0
      AND ps.allow_backorder    = FALSE
      AND ps.updated_at         < v_cutoff_stock;

    IF NOT p_dry_run THEN
        UPDATE products p
        SET
            is_active  = FALSE,
            updated_at = NOW()
        FROM product_stock ps
        WHERE ps.product_id       = p.id
          AND p.is_active         = TRUE
          AND ps.quantity_available = 0
          AND ps.allow_backorder  = FALSE
          AND ps.updated_at       < v_cutoff_stock;

        GET DIAGNOSTICS v_affected = ROW_COUNT;
        p_productos_desactivados := v_affected;

        -- Registrar en audit_log si hubo cambios
        IF v_affected > 0 THEN
            INSERT INTO audit_logs (table_name, record_id, action, new_values)
            SELECT 'products', p.id, 'UPDATE',
                   jsonb_build_object('is_active', FALSE, 'reason', 'sp_mantenimiento_OP1_sin_stock')
            FROM products p
            JOIN product_stock ps ON ps.product_id = p.id
            WHERE p.is_active         = FALSE
              AND ps.quantity_available = 0
              AND p.updated_at        >= NOW() - INTERVAL '5 seconds';
        END IF;
    END IF;

    v_resumen := v_resumen ||
        'OP-1 Productos desactivados: ' || p_productos_desactivados || chr(10);
    RAISE NOTICE '% OP-1 completada. Afectados: %', v_modo, p_productos_desactivados;

    -- ══════════════════════════════════════════════════════════════════════
    -- OP-2: VACIAR CARRITOS ABANDONADOS
    --       Condición: cart.updated_at < cutoff Y ningún ítem modificado recientemente
    -- ══════════════════════════════════════════════════════════════════════

    RAISE NOTICE '% OP-2: Identificando carritos abandonados (> % días)...', v_modo, p_dias_carrito_abandonado;

    -- Identificar carritos abandonados (con ítems pero sin actividad)
    SELECT ARRAY_AGG(c.id)
    INTO v_cart_ids
    FROM carts c
    JOIN cart_items ci ON ci.cart_id = c.id
    WHERE c.updated_at < v_cutoff_carrito
      AND NOT EXISTS (
          -- Excluir si algún ítem fue actualizado recientemente
          SELECT 1 FROM cart_items ci2
          WHERE ci2.cart_id   = c.id
            AND ci2.updated_at >= v_cutoff_carrito
      )
    GROUP BY c.id;

    -- Contar carritos únicos que se vaciarían
    p_carritos_vaciados := COALESCE(ARRAY_LENGTH(v_cart_ids, 1), 0);

    -- Contar ítems que se eliminarían
    SELECT COALESCE(COUNT(*), 0)::INTEGER INTO p_items_carrito_eliminados
    FROM cart_items
    WHERE cart_id = ANY(v_cart_ids);

    IF NOT p_dry_run AND p_carritos_vaciados > 0 THEN
        DELETE FROM cart_items
        WHERE cart_id = ANY(v_cart_ids);

        GET DIAGNOSTICS p_items_carrito_eliminados = ROW_COUNT;

        -- Actualizar el timestamp del carrito para reflejar el vaciado
        UPDATE carts
        SET updated_at = NOW()
        WHERE id = ANY(v_cart_ids);

        RAISE NOTICE '% OP-2: Eliminados % ítems de % carritos abandonados.',
            v_modo, p_items_carrito_eliminados, p_carritos_vaciados;
    END IF;

    v_resumen := v_resumen ||
        'OP-2 Carritos vaciados: ' || p_carritos_vaciados ||
        ' (' || p_items_carrito_eliminados || ' ítems)' || chr(10);

    -- ══════════════════════════════════════════════════════════════════════
    -- OP-3: PURGAR HISTORIAL DE ESTADOS OBSOLETO
    --       Solo se purgan registros intermedios de órdenes DELIVERED
    --       Se conserva SIEMPRE el último registro (current state)
    -- ══════════════════════════════════════════════════════════════════════

    RAISE NOTICE '% OP-3: Purgando historial de estados > % días de órdenes entregadas...', v_modo, p_dias_historial_obsoleto;

    -- Contar registros que se eliminarían (conserva el último por orden)
    SELECT COUNT(*)::INTEGER INTO p_historial_purgado
    FROM order_status_history osh
    JOIN orders o ON o.id = osh.order_id
    WHERE o.status      = 'delivered'
      AND osh.changed_at < v_cutoff_historial
      AND osh.id NOT IN (
          -- Conservar el último registro de cada orden
          SELECT MAX(osh2.id)
          FROM order_status_history osh2
          WHERE osh2.order_id = osh.order_id
      );

    IF NOT p_dry_run THEN
        DELETE FROM order_status_history osh
        USING orders o
        WHERE o.id          = osh.order_id
          AND o.status      = 'delivered'
          AND osh.changed_at < v_cutoff_historial
          AND osh.id NOT IN (
              SELECT MAX(osh2.id)
              FROM order_status_history osh2
              WHERE osh2.order_id = osh.order_id
          );

        GET DIAGNOSTICS p_historial_purgado = ROW_COUNT;
    END IF;

    v_resumen := v_resumen ||
        'OP-3 Historial purgado: ' || p_historial_purgado || ' registros' || chr(10);
    RAISE NOTICE '% OP-3 completada. Purgados: % registros.', v_modo, p_historial_purgado;

    -- ══════════════════════════════════════════════════════════════════════
    -- OP-4: RECALIBRAR STOCK RESERVADO
    --       Recalcula quantity_reserved comparando con órdenes activas reales.
    --       Corrige la deriva acumulada por fallos del sistema o bugs.
    -- ══════════════════════════════════════════════════════════════════════

    RAISE NOTICE '% OP-4: Recalibrando quantity_reserved en product_stock...', v_modo;

    -- Contar cuántos productos tienen un reserved desincronizado
    SELECT COUNT(*)::INTEGER INTO p_stock_recalibrado
    FROM product_stock ps
    WHERE ps.quantity_reserved != (
        SELECT COALESCE(SUM(oi.quantity), 0)
        FROM order_items oi
        JOIN orders o ON o.id = oi.order_id
        WHERE oi.product_id = ps.product_id
          AND o.status IN ('pending', 'confirmed', 'processing')
    );

    IF NOT p_dry_run THEN
        -- Actualizar quantity_reserved con el valor real calculado desde las órdenes
        UPDATE product_stock ps
        SET
            quantity_reserved = (
                SELECT COALESCE(SUM(oi.quantity), 0)
                FROM order_items oi
                JOIN orders o ON o.id = oi.order_id
                WHERE oi.product_id = ps.product_id
                  AND o.status IN ('pending', 'confirmed', 'processing')
            ),
            updated_at = NOW()
        WHERE ps.quantity_reserved != (
            SELECT COALESCE(SUM(oi.quantity), 0)
            FROM order_items oi
            JOIN orders o ON o.id = oi.order_id
            WHERE oi.product_id = ps.product_id
              AND o.status IN ('pending', 'confirmed', 'processing')
        );

        GET DIAGNOSTICS p_stock_recalibrado = ROW_COUNT;
    END IF;

    v_resumen := v_resumen ||
        'OP-4 Stock recalibrado: ' || p_stock_recalibrado || ' productos' || chr(10);
    RAISE NOTICE '% OP-4 completada. Recalibrados: % productos.', v_modo, p_stock_recalibrado;

    -- ══════════════════════════════════════════════════════════════════════
    -- FASE 5: REGISTRO EN AUDIT_LOG (solo en ejecución real)
    -- ══════════════════════════════════════════════════════════════════════

    IF NOT p_dry_run THEN
        INSERT INTO audit_logs (
            table_name, record_id, action, new_values
        )
        VALUES (
            'MAINTENANCE_JOB',
            0,  -- record_id = 0 para operaciones de mantenimiento global
            'UPDATE',
            jsonb_build_object(
                'sp_name',                    'sp_mantenimiento_inventario',
                'executed_at',                NOW(),
                'p_dias_sin_stock',           p_dias_sin_stock,
                'p_dias_carrito_abandonado',  p_dias_carrito_abandonado,
                'p_dias_historial_obsoleto',  p_dias_historial_obsoleto,
                'productos_desactivados',     p_productos_desactivados,
                'carritos_vaciados',          p_carritos_vaciados,
                'items_carrito_eliminados',   p_items_carrito_eliminados,
                'historial_purgado',          p_historial_purgado,
                'stock_recalibrado',          p_stock_recalibrado
            )
        );
    END IF;

    -- ══════════════════════════════════════════════════════════════════════
    -- FASE 6: RETORNO
    -- ══════════════════════════════════════════════════════════════════════
    p_status_code    := 0;
    p_status_message := v_modo || 'Mantenimiento completado exitosamente.' || chr(10) || v_resumen;

    RAISE NOTICE '% sp_mantenimiento_inventario COMPLETADO.', v_modo;

EXCEPTION
    WHEN OTHERS THEN
        p_status_code    := 99;
        p_status_message := 'ERROR [99] durante mantenimiento: ' || SQLERRM ||
                            ' | SQLSTATE: ' || SQLSTATE;
        RAISE WARNING 'sp_mantenimiento_inventario falló: %', SQLERRM;
END;
$$;

-- Documentación del SP en el catálogo de PostgreSQL
COMMENT ON PROCEDURE sp_mantenimiento_inventario(INTEGER, INTEGER, INTEGER, BOOLEAN, INTEGER, INTEGER, INTEGER, INTEGER, INTEGER, INTEGER, TEXT)
    IS 'SP de Mantenimiento: Realiza 4 operaciones masivas de limpieza: desactiva productos sin stock, vacía carritos abandonados, purga historial obsoleto de estados y recalibra stock reservado. Soporta modo dry_run para evaluar impacto antes de ejecutar. Seguro para ejecución periódica como cron job.';
