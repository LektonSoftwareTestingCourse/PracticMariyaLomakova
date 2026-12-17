package com.processing.e2e.tests;

import com.fasterxml.jackson.core.JsonProcessingException;
import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import io.qameta.allure.Allure;
import io.restassured.config.RestAssuredConfig;
import io.restassured.response.Response;
import io.restassured.specification.RequestSpecification;

import java.io.IOException;
import java.math.BigDecimal;
import java.nio.file.Files;
import java.nio.file.Path;
import java.sql.DriverManager;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.Instant;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.concurrent.ThreadLocalRandom;
import java.util.concurrent.atomic.AtomicInteger;

import static io.restassured.RestAssured.given;
import static io.restassured.config.HttpClientConfig.httpClientConfig;
import static org.testng.Assert.assertEquals;
import static org.testng.Assert.assertTrue;

final class Practice7Support {
    private static final ObjectMapper JSON = new ObjectMapper();
    private static final AtomicInteger STAN = new AtomicInteger(ThreadLocalRandom.current().nextInt(100_000, 900_000));

    private final String gatewayUrl = setting("GATEWAY_URL");
    private final String notificationUrl = setting("NOTIFICATION_URL");
    private final String proxyUrl = setting("PROXY_URL");
    private final String jdbcUrl = setting("JDBC_URL");

    String createCard(Evidence evidence, long balance, long dailyLimit, long monthlyLimit) {
        var request = Map.of("bin", "400000", "cardholderName", "PRACTICE TEST",
                "currencyCode", "643", "initialBalance", balance, "dailyLimit", dailyLimit, "monthlyLimit", monthlyLimit);
        HttpResult result = post(gatewayUrl, "/api/cards", request);
        evidence.put("createCardRequest", request);
        evidence.put("createCardResponse", result);
        assertEquals(result.status(), 201, "Создание тестовой карты через Gateway");
        assertEquals(result.body().path("status").asText(), "ACTIVE", "Статус созданной карты");
        String pan = result.body().path("pan").asText();
        assertTrue(pan.matches("\\d{16}"), "PAN созданной карты");
        evidence.put("pan", pan);
        return pan;
    }

    Purchase purchase(String pan, long amount, Instant time) {
        String stan = String.format(Locale.ROOT, "%06d", STAN.incrementAndGet());
        return new Purchase(pan, stan, "TM" + stan, "MERCHANTX" + stan, amount, time);
    }

    HttpResult authorize(Evidence evidence, String key, Purchase purchase) {
        var request = Map.ofEntries(
                Map.entry("pan", purchase.pan()), Map.entry("stan", purchase.stan()),
                Map.entry("terminalId", purchase.terminalId()), Map.entry("merchantId", purchase.merchantId()),
                Map.entry("amount", purchase.amount()), Map.entry("transmissionDateTime", purchase.time().toString()),
                Map.entry("mti", "0100"), Map.entry("processingCode", "000000"), Map.entry("currencyCode", "643"),
                Map.entry("terminalType", "POS"), Map.entry("mcc", "5411"),
                Map.entry("acquirerId", "ACQ001"), Map.entry("issuerId", "ISS001"));
        evidence.put(key + "Request", request);
        HttpResult result = post(gatewayUrl, "/api/transactions", request);
        evidence.put(key + "Response", result);
        return result;
    }

    HttpResult rollback(Evidence evidence, String key, String pan, String rrn, long amount) {
        var request = Map.of("pan", pan, "rrn", rrn, "amount", amount);
        evidence.put(key + "Request", request);
        HttpResult result = post(gatewayUrl, "/api/cards/" + pan + "/rollback", request);
        evidence.put(key + "Response", result);
        return result;
    }

    void allowSwitchPublication(boolean enabled) {
        HttpResult response = post(proxyUrl, "/proxies/switch-amqp", Map.of("enabled", enabled));
        assertEquals(response.status(), 200, "Управление AMQP-соединением Switch");
        assertEquals(response.body().path("enabled").asBoolean(!enabled), enabled, "Состояние прокси Switch");
    }

    Snapshot snapshot(String pan) {
        List<BigDecimal> balances = select("SELECT available_balance FROM cards WHERE pan = ?",
                pan, row -> money(row, "available_balance"));
        assertEquals(balances.size(), 1, "Ровно одна карта в тестовой БД");
        List<Usage> usage = select("""
                SELECT usage_date, daily_amount, monthly_amount FROM limit_usage WHERE pan = ? ORDER BY usage_date
                """, pan, row -> new Usage(row.getString("usage_date"), money(row, "daily_amount"),
                money(row, "monthly_amount")));
        List<Reservation> reservations = select("""
                SELECT rrn, status, reservation_amount FROM reservations WHERE pan = ? ORDER BY rrn
                """, pan, row -> new Reservation(row.getString("rrn"), row.getString("status"),
                money(row, "reservation_amount")));
        List<Rollback> rollbacks = select("""
                SELECT rrn, rollback_amount FROM reservation_rollbacks WHERE pan = ? ORDER BY rrn, id
                """, pan, row -> new Rollback(row.getString("rrn"), money(row, "rollback_amount")));
        return new Snapshot(balances.getFirst(), usage, reservations, rollbacks);
    }

    Trace trace(Purchase purchase) {
        HttpResult search = result(request(gatewayUrl).queryParam("pan", purchase.pan())
                .queryParam("limit", 100).get("/api/transactions/search"));
        assertEquals(search.status(), 200, "Доступность поиска Gateway / Logger");
        JsonNode transactions = search.body().path("transactions");
        assertTrue(transactions.isArray(), "Формат списка транзакций");
        List<JsonNode> matching = new ArrayList<>();
        for (JsonNode transaction : transactions) {
            if (purchase.stan().equals(transaction.path("stan").asText())) {
                matching.add(transaction);
            }
        }

        HttpResult notificationHistory = result(request(notificationUrl).queryParam("size", 100)
                .get("/api/notifications"));
        assertEquals(notificationHistory.status(), 200, "Доступность Notification Service");
        JsonNode content = notificationHistory.body().path("content");
        assertTrue(content.isArray(), "Формат списка уведомлений");
        List<Notification> notifications = new ArrayList<>();
        for (JsonNode row : content) {
            JsonNode payload = json(row.path("payload").asText());
            if (purchase.pan().equals(payload.path("pan").asText())) {
                notifications.add(new Notification(row.path("eventType").asText(), row.path("routingKey").asText(),
                        payload.path("rrn").asText(), payload));
            }
        }

        List<StoredTransaction> stored = select("""
                SELECT rrn, stan, status, amount, decline_reason, auth_code
                FROM transactions WHERE pan = ? AND stan = ? ORDER BY id
                """, purchase.pan(), row -> new StoredTransaction(row.getString("rrn"), row.getString("stan"),
                row.getString("status"), money(row, "amount"), row.getString("decline_reason"),
                row.getString("auth_code")), purchase.stan());
        return new Trace(matching, stored, notifications);
    }

    interface ReadRow<T> {
        T read(ResultSet row) throws SQLException;
    }

    private <T> List<T> select(String sql, String pan, ReadRow<T> readRow, String... tail) {
        try (var connection = DriverManager.getConnection(jdbcUrl, "smp", "smp")) {
            connection.setReadOnly(true);
            try (var statement = connection.prepareStatement(sql)) {
                statement.setQueryTimeout(5);
                statement.setString(1, pan);
                for (int i = 0; i < tail.length; i++) {
                    statement.setString(i + 2, tail[i]);
                }
                try (var rows = statement.executeQuery()) {
                    List<T> result = new ArrayList<>();
                    while (rows.next()) {
                        result.add(readRow.read(rows));
                    }
                    return result;
                }
            }
        } catch (SQLException exception) {
            throw new IllegalStateException("Не удалось прочитать состояние тестовой БД", exception);
        }
    }

    private static BigDecimal money(ResultSet row, String name) throws SQLException {
        return row.getBigDecimal(name).stripTrailingZeros();
    }

    private static HttpResult post(String address, String path, Map<String, ?> body) {
        return result(request(address).contentType("application/json").body(body).post(path));
    }

    private static RequestSpecification request(String address) {
        return given().baseUri(address).config(RestAssuredConfig.config().httpClient(
                httpClientConfig().setParam("http.connection.timeout", 5_000)
                        .setParam("http.socket.timeout", 15_000)));
    }

    private static HttpResult result(Response response) {
        String raw = response.asString();
        return new HttpResult(response.statusCode(), json(raw));
    }

    private static JsonNode json(String raw) {
        if (raw.isBlank()) {
            return JSON.nullNode();
        }
        try {
            return JSON.readTree(raw);
        } catch (JsonProcessingException exception) {
            return JSON.getNodeFactory().textNode(raw);
        }
    }

    private static String setting(String name) {
        String key = "PRACTICE7_" + name;
        String value = System.getenv(key);
        if (value == null || value.isBlank()) {
            throw new IllegalStateException("Запустите стенд через scripts/run-practice-7.sh. Отсутствует " + key);
        }
        return value;
    }

    record Purchase(String pan, String stan, String terminalId, String merchantId, long amount, Instant time) {
    }

    record HttpResult(int status, JsonNode body) {
        String field(String field) {
            return body.path(field).asText(null);
        }
    }

    record Snapshot(BigDecimal balance, List<Usage> usage, List<Reservation> reservations, List<Rollback> rollbacks) {
    }

    record Usage(String date, BigDecimal daily, BigDecimal monthly) {
    }

    record Reservation(String rrn, String status, BigDecimal amount) {
    }

    record Rollback(String rrn, BigDecimal amount) {
    }

    record Trace(List<JsonNode> loggerResults, List<StoredTransaction> storedTransactions, List<Notification> notifications) {
        List<Notification> events(String type) {
            return notifications.stream().filter(notification -> type.equals(notification.type())).toList();
        }
    }

    record StoredTransaction(String rrn, String stan, String status, BigDecimal amount, String reason, String authCode) {
    }

    record Notification(String type, String routingKey, String rrn, JsonNode payload) {
    }

    static final class Evidence implements AutoCloseable {
        private static final List<String> SNAPSHOTS = List.of("initial", "before", "afterFirst", "after");
        private final String scenario;
        private final Map<String, Object> values = new LinkedHashMap<>();

        Evidence(String scenario) {
            this.scenario = scenario;
            put("scenario", scenario);
            put("startedAt", Instant.now().toString());
        }

        void put(String key, Object value) {
            values.put(key, value);
        }

        @Override
        public void close() throws IOException {
            Path directory = Path.of(setting("EVIDENCE_DIR"));
            Files.createDirectories(directory);
            Files.writeString(directory.resolve(scenario + ".json"),
                    JSON.writerWithDefaultPrettyPrinter().writeValueAsString(values) + System.lineSeparator());
            Allure.getLifecycle().updateTestCase(test -> test.setName(scenario + " " + test.getName()));
            Map<String, Object> responses = new LinkedHashMap<>();
            Map<String, Object> snapshots = new LinkedHashMap<>();
            values.forEach((name, value) -> {
                if (name.endsWith("Response")) {
                    responses.put(name, value);
                }
                if (SNAPSHOTS.contains(name)) {
                    snapshots.put(name, value);
                }
            });
            attach("Ответы HTTP", responses);
            attach("Состояние данных", snapshots);
            if (values.containsKey("trace")) {
                attach("Асинхронный след", values.get("trace"));
            }
        }

        private static void attach(String name, Object data) throws JsonProcessingException {
            Allure.addAttachment(name, "application/json",
                    JSON.writerWithDefaultPrettyPrinter().writeValueAsString(data), ".json");
        }
    }
}
