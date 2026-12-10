-- Huella de la base: por cada tabla, cantidad de filas y un md5 de todo su contenido;
-- por cada secuencia, su último valor (para que los números de pedido sigan donde iban).
-- Se corre igual en el servidor viejo y en el nuevo: si las dos salidas coinciden,
-- la base llegó completa, fila por fila.
\set ON_ERROR_STOP on
SET TimeZone = 'UTC';
SET DateStyle = 'ISO, MDY';
SET IntervalStyle = 'postgres';
SET extra_float_digits = 1;
SET bytea_output = 'hex';

SELECT 'tabla ' || format('%I.%I', table_schema, table_name) || ' ' ||
       (xpath('/row/r/text()', query_to_xml(format(
          'select count(*) || '' '' || coalesce(md5(string_agg(t::text, E''\n'' order by t::text collate "C")), ''-'') as r from %I.%I t',
          table_schema, table_name), false, true, '')))[1]::text
FROM information_schema.tables
WHERE table_type = 'BASE TABLE'
  AND table_schema NOT IN ('pg_catalog', 'information_schema');

SELECT 'secuencia ' || format('%I.%I', schemaname, sequencename) || ' ' || coalesce(last_value::text, 'sin-usar')
FROM pg_sequences;
