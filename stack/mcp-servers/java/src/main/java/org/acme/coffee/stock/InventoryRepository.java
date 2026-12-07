package org.acme.coffee.stock;

import java.util.Comparator;
import java.util.List;
import java.util.Locale;
import java.util.Optional;
import java.util.concurrent.ThreadLocalRandom;
import java.util.function.Supplier;

import com.fasterxml.jackson.core.JsonProcessingException;
import com.fasterxml.jackson.databind.ObjectMapper;

import io.opentelemetry.api.trace.Span;
import io.opentelemetry.api.trace.SpanKind;
import io.opentelemetry.api.trace.StatusCode;
import io.opentelemetry.api.trace.Tracer;
import io.opentelemetry.context.Scope;
import jakarta.enterprise.context.ApplicationScoped;
import jakarta.inject.Inject;

/**
 * The coffee shops' inventory "database". The rows are hard-coded (same data as the Python server),
 * but every read behaves and is traced like a PostgreSQL query through JDBC: a CLIENT span named
 * "SELECT coffee_inventory.<table>" with the OpenTelemetry database attributes, the SQL text and
 * parameters as MLflow span inputs, the rows as outputs, and 40-250 ms of latency.
 */
@ApplicationScoped
public class InventoryRepository {

    public record Shop(String shopId, String name, String city) {}

    public record StockItem(String shopId, String product, double quantity, String unit, double reorderLevel) {}

    public record LowStock(String shop, String product, double quantity, String unit, double reorderLevel,
                           long percentOfReorderLevel) {}

    static final List<Shop> SHOPS = List.of(
            new Shop("AMS-01", "Amsterdam Centraal", "Amsterdam"),
            new Shop("BRU-01", "Brussels Grand Place", "Brussels"),
            new Shop("GNT-01", "Ghent Korenmarkt", "Ghent"),
            new Shop("ANR-01", "Antwerp Meir", "Antwerp"));

    static final List<StockItem> INVENTORY = List.of(
            new StockItem("AMS-01", "espresso beans", 42, "kg", 20), new StockItem("AMS-01", "decaf beans", 3.5, "kg", 5),
            new StockItem("AMS-01", "whole milk", 120, "l", 60), new StockItem("AMS-01", "oat milk", 14, "l", 40),
            new StockItem("AMS-01", "paper cups", 2600, "pcs", 1500), new StockItem("AMS-01", "pumpkin spice syrup", 1, "l", 4),
            new StockItem("BRU-01", "espresso beans", 18, "kg", 20), new StockItem("BRU-01", "decaf beans", 6, "kg", 5),
            new StockItem("BRU-01", "whole milk", 95, "l", 60), new StockItem("BRU-01", "oat milk", 55, "l", 40),
            new StockItem("BRU-01", "paper cups", 900, "pcs", 1500), new StockItem("BRU-01", "pumpkin spice syrup", 6, "l", 4),
            new StockItem("GNT-01", "espresso beans", 25, "kg", 15), new StockItem("GNT-01", "decaf beans", 4, "kg", 3),
            new StockItem("GNT-01", "whole milk", 30, "l", 40), new StockItem("GNT-01", "oat milk", 41, "l", 30),
            new StockItem("GNT-01", "paper cups", 1800, "pcs", 1000), new StockItem("GNT-01", "pumpkin spice syrup", 2, "l", 3),
            new StockItem("ANR-01", "espresso beans", 31, "kg", 20), new StockItem("ANR-01", "decaf beans", 7.5, "kg", 5),
            new StockItem("ANR-01", "whole milk", 88, "l", 60), new StockItem("ANR-01", "oat milk", 12, "l", 30),
            new StockItem("ANR-01", "paper cups", 3100, "pcs", 1500), new StockItem("ANR-01", "pumpkin spice syrup", 5, "l", 3));

    private static final String DB_SYSTEM = "postgresql";
    private static final String DB_NAME = "coffee_inventory";

    @Inject
    Tracer tracer;

    @Inject
    ObjectMapper json;

    public List<Shop> shops() {
        return query("SELECT shop_id, name, city FROM shops ORDER BY name", List.of(), () -> SHOPS);
    }

    public Optional<Shop> shop(String nameOrCity) {
        String key = nameOrCity == null ? "" : nameOrCity.strip().toLowerCase(Locale.ROOT);
        List<Shop> rows = query("SELECT shop_id, name, city FROM shops WHERE lower(name) LIKE ? OR lower(city) = ?",
                List.of("%" + key + "%", key), () -> SHOPS.stream()
                        .filter(s -> !key.isEmpty() && (s.shopId().equalsIgnoreCase(key)
                                || s.name().toLowerCase(Locale.ROOT).contains(key)
                                || s.city().equalsIgnoreCase(key)))
                        .limit(1).toList());
        return rows.stream().findFirst();
    }

    public List<StockItem> stock(String shopId, String product) {
        String p = product == null ? "" : product.strip().toLowerCase(Locale.ROOT);
        String sql = "SELECT product, quantity, unit, reorder_level FROM inventory WHERE shop_id = ?"
                + (p.isEmpty() ? "" : " AND lower(product) LIKE ?") + " ORDER BY product";
        List<Object> params = p.isEmpty() ? List.of(shopId) : List.of(shopId, "%" + p + "%");
        return query(sql, params, () -> INVENTORY.stream()
                .filter(i -> i.shopId().equals(shopId) && i.product().contains(p)).toList());
    }

    public List<LowStock> lowStock(int maxPercent) {
        return query("""
                SELECT s.name AS shop, i.product, i.quantity, i.unit, i.reorder_level,
                       round(100 * i.quantity / i.reorder_level) AS percent_of_reorder_level
                  FROM inventory i JOIN shops s ON s.shop_id = i.shop_id
                 WHERE i.quantity < i.reorder_level AND 100 * i.quantity / i.reorder_level <= ?
                 ORDER BY percent_of_reorder_level""", List.of(maxPercent), () -> INVENTORY.stream()
                .filter(i -> i.quantity() < i.reorderLevel())
                .map(i -> new LowStock(nameOf(i.shopId()), i.product(), i.quantity(), i.unit(), i.reorderLevel(),
                        Math.round(100 * i.quantity() / i.reorderLevel())))
                .filter(l -> l.percentOfReorderLevel() <= maxPercent)
                .sorted(Comparator.comparingLong(LowStock::percentOfReorderLevel))
                .toList());
    }

    private static String nameOf(String shopId) {
        return SHOPS.stream().filter(s -> s.shopId().equals(shopId)).map(Shop::name).findFirst().orElse(shopId);
    }

    /** One "query": a CLIENT span like the OpenTelemetry JDBC instrumentation creates. */
    private <T> List<T> query(String sql, List<?> params, Supplier<List<T>> rows) {
        String statement = sql.strip().replaceAll("\\s+", " ");
        String operation = statement.substring(0, statement.indexOf(' ')).toUpperCase(Locale.ROOT);
        String table = statement.replaceAll("(?i).*?\\bFROM\\s+(\\w+).*", "$1");
        Span span = tracer.spanBuilder(operation + " " + DB_NAME + "." + table)
                .setSpanKind(SpanKind.CLIENT)
                .setAttribute("db.system", DB_SYSTEM)
                .setAttribute("db.system.name", DB_SYSTEM)
                .setAttribute("db.namespace", DB_NAME)
                .setAttribute("db.name", DB_NAME)
                .setAttribute("db.user", "stock_reader")
                .setAttribute("db.operation.name", operation)
                .setAttribute("db.collection.name", table)
                .setAttribute("db.query.text", statement)
                .setAttribute("db.statement", statement)
                .setAttribute("server.address", "inventory-db.coffee.svc")
                .setAttribute("server.port", 5432L)
                .setAttribute("mlflow.spanType", "RETRIEVER")
                .setAttribute("mlflow.spanInputs", toJson(new SqlInput(statement, params)))
                .startSpan();
        try (Scope ignored = span.makeCurrent()) {
            // network round trip + planning + execution: what a real query on a busy database costs
            Thread.sleep(ThreadLocalRandom.current().nextLong(40, 250));
            List<T> result = rows.get();
            span.setAttribute("db.response.returned_rows", (long) result.size());
            span.setAttribute("mlflow.spanOutputs", toJson(result));
            return result;
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            span.setStatus(StatusCode.ERROR, "interrupted");
            throw new IllegalStateException(e);
        } finally {
            span.end();
        }
    }

    record SqlInput(String sql, List<?> params) {}

    String toJson(Object value) {
        try {
            return json.writeValueAsString(value);
        } catch (JsonProcessingException e) {
            return String.valueOf(value);
        }
    }
}
