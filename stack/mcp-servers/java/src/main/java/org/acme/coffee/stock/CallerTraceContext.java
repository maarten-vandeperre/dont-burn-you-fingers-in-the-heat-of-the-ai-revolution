package org.acme.coffee.stock;

import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Optional;

import io.opentelemetry.api.OpenTelemetry;
import io.opentelemetry.api.trace.Span;
import io.opentelemetry.context.Context;
import io.opentelemetry.context.propagation.TextMapGetter;
import io.vertx.core.MultiMap;
import io.vertx.ext.web.Router;
import jakarta.enterprise.context.ApplicationScoped;
import jakarta.enterprise.event.Observes;
import jakarta.inject.Inject;

/**
 * Continues the caller's trace in the tool spans.
 *
 * The MCP client (OGX in the Gen AI playground) sends the W3C {@code traceparent} header with every
 * MCP request. The tool, however, runs on a worker thread without that request's context: the MCP
 * extension's own spans only join a trace through params._meta (not sent by OGX), and its /mcp route
 * gets no recorded HTTP server span. So this handler, in front of /mcp, remembers the caller's trace
 * context per MCP session (Mcp-Session-Id header = McpConnection id, which a tool can inject).
 * OGX opens a session per tool invocation, so "the session's latest caller" is the right parent.
 */
@ApplicationScoped
public class CallerTraceContext {

    private static final int MAX_SESSIONS = 1000;

    private static final TextMapGetter<MultiMap> HEADERS = new TextMapGetter<>() {
        @Override
        public Iterable<String> keys(MultiMap carrier) {
            return carrier.names();
        }

        @Override
        public String get(MultiMap carrier, String key) {
            return carrier == null ? null : carrier.get(key);
        }
    };

    /** session id -> trace context of the last request in it (bounded, oldest sessions dropped) */
    private final Map<String, Context> bySession = new LinkedHashMap<>(64, 0.75f, true) {
        @Override
        protected boolean removeEldestEntry(Map.Entry<String, Context> eldest) {
            return size() > MAX_SESSIONS;
        }
    };

    @Inject
    OpenTelemetry openTelemetry;

    void register(@Observes Router router) {
        router.route("/mcp*").order(-100).handler(rc -> {
            String session = rc.request().getHeader("Mcp-Session-Id");
            if (session != null) {
                Context caller = openTelemetry.getPropagators().getTextMapPropagator()
                        .extract(Context.root(), rc.request().headers(), HEADERS);
                if (Span.fromContext(caller).getSpanContext().isValid()) {
                    synchronized (bySession) {
                        bySession.put(session, caller);
                    }
                }
            }
            rc.next();
        });
    }

    /** The caller's trace context of the given MCP session, if it sent one. */
    Optional<Context> forSession(String session) {
        if (session == null) {
            return Optional.empty();
        }
        synchronized (bySession) {
            return Optional.ofNullable(bySession.get(session));
        }
    }
}
