package org.acme.coffee.stock;

import java.util.Map;
import java.util.function.Supplier;

import io.opentelemetry.api.trace.Span;
import io.opentelemetry.api.trace.Tracer;
import io.opentelemetry.context.Scope;
import io.quarkiverse.mcp.server.McpConnection;
import io.quarkiverse.mcp.server.Tool;
import io.quarkus.logging.Log;
import io.quarkiverse.mcp.server.ToolArg;
import jakarta.inject.Inject;

/**
 * coffee-stock (Java): the same MCP tools as the Python server in ../python, on the same data.
 * Streamable HTTP at /mcp (quarkus-mcp-server-http). Each tool call is traced, in the caller's trace
 * (W3C traceparent header, see CallerTraceContext):
 *   caller's MCP span (OGX: invoke_mcp_tool -> POST)
 *     -> tool get_stock (TOOL span for MLflow)
 *       -> SELECT coffee_inventory.inventory (database span, see InventoryRepository)
 */
public class StockTools {

    @Inject
    InventoryRepository inventory;

    @Inject
    Tracer tracer;

    @Inject
    CallerTraceContext callers;

    @Tool(description = "List the coffee shops (id, name, city) whose stock this server knows.")
    String list_shops(McpConnection connection) {
        return traced(connection, "list_shops", Map.of(), () -> Map.of("shops", inventory.shops()));
    }

    @Tool(description = "Current stock of one coffee shop: quantity, unit and reorder level per product.")
    String get_stock(
            @ToolArg(description = "Shop name, city or id, e.g. \"Ghent\" or \"Amsterdam Centraal\"") String shop,
            @ToolArg(description = "Optional product filter, e.g. \"oat milk\"; empty for all products",
                    required = false, defaultValue = "") String product,
            McpConnection connection) {
        return traced(connection, "get_stock", Map.of("shop", shop, "product", product), () -> inventory.shop(shop)
                .<Object>map(s -> Map.of("shop", s.name(), "stock", inventory.stock(s.shopId(), product)))
                .orElseGet(() -> Map.of("error", "unknown shop '" + shop + "'",
                        "shops", InventoryRepository.SHOPS.stream().map(InventoryRepository.Shop::name).toList())));
    }

    @Tool(description = "Products below their reorder level in any shop, lowest first.")
    String find_low_stock(
            @ToolArg(description = "Only items at or below this percentage of their reorder level (100 = everything "
                    + "that needs reordering, 50 = only the urgent ones)", required = false, defaultValue = "100")
            int max_percent,
            McpConnection connection) {
        return traced(connection, "find_low_stock", Map.of("max_percent", max_percent),
                () -> Map.of("low_stock", inventory.lowStock(max_percent)));
    }

    /** A TOOL span around the tool body (MLflow shows its inputs / outputs), result as JSON text. */
    /** connection: the MCP session of the call (not part of the tool's input schema) */
    private String traced(McpConnection connection, String tool, Map<String, ?> args, Supplier<?> body) {
        var builder = tracer.spanBuilder("tool " + tool);
        // child of the caller's span (OGX's MCP call), see CallerTraceContext
        callers.forSession(connection.id()).ifPresent(builder::setParent);
        Span span = builder
                .setAttribute("mlflow.spanType", "TOOL")
                .setAttribute("mlflow.spanInputs", inventory.toJson(args))
                .setAttribute("mcp.server", "coffee-stock-mcp-java")
                .setAttribute("mcp.tool.name", tool)
                .startSpan();
        Log.debugf("tool %s trace=%s", tool, span.getSpanContext().getTraceId());
        try (Scope ignored = span.makeCurrent()) {
            String result = inventory.toJson(body.get());
            span.setAttribute("mlflow.spanOutputs", result);
            return result;
        } finally {
            span.end();
        }
    }
}
