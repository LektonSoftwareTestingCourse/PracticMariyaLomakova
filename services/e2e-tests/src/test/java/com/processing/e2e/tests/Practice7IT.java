package com.processing.e2e.tests;

import org.awaitility.core.ConditionFactory;
import org.awaitility.core.ConditionTimeoutException;
import org.testng.IMethodInstance;
import org.testng.IMethodInterceptor;
import org.testng.ITestContext;
import org.testng.annotations.Listeners;
import org.testng.annotations.Test;
import org.testng.asserts.SoftAssert;

import java.math.BigDecimal;
import java.time.Duration;
import java.time.Instant;
import java.time.ZoneOffset;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.List;
import java.util.Objects;
import java.util.concurrent.atomic.AtomicReference;
import java.util.function.Consumer;

import static com.processing.e2e.tests.Practice7Support.Evidence;
import static com.processing.e2e.tests.Practice7Support.HttpResult;
import static com.processing.e2e.tests.Practice7Support.Purchase;
import static com.processing.e2e.tests.Practice7Support.Snapshot;
import static com.processing.e2e.tests.Practice7Support.Trace;
import static org.awaitility.Awaitility.await;
import static org.testng.Assert.assertEquals;
import static org.testng.Assert.assertTrue;

@Listeners(Practice7IT.ExecutionOrder.class)
public class Practice7IT {
    private static final String RESERVE = "CardServiceReserveEvent";
    private static final String ROLLBACK = "CardServiceRollbackEvent";
    private static final Duration ARRIVAL_TIMEOUT = Duration.ofSeconds(12);
    private static final Duration ABSENCE_WINDOW = Duration.ofSeconds(5);
    private static final Duration POLL = Duration.ofMillis(200);

    @Test
    public void sc001ApprovedPurchase() throws Exception {
        Practice7Support smp = new Practice7Support();
        try (Evidence evidence = new Evidence("SC-001")) {
            SoftAssert checks = new SoftAssert();
            String pan = smp.createCard(evidence, 10_000, 50_000, 500_000);
            Purchase purchase = smp.purchase(pan, 1_500, Instant.now());
            Snapshot before = smp.snapshot(pan);
            evidence.put("before", before);

            HttpResult response = smp.authorize(evidence, "purchase", purchase);
            Snapshot after = smp.snapshot(pan);
            evidence.put("after", after);

            checkDecision(checks, response, purchase, "APPROVED", "00", null);
            checkAmount(checks, after.balance(), 8_500, "Данные: баланс после покупки");
            checks.assertEquals(after.reservations().size(), 1, "Данные: один резерв");
            if (after.reservations().size() == 1) {
                var reserve = after.reservations().getFirst();
                checks.assertEquals(reserve.rrn(), response.field("rrn"), "Данные: RRN резерва");
                checks.assertEquals(reserve.status(), "RESERVED", "Данные: статус резерва");
                checkAmount(checks, reserve.amount(), purchase.amount(), "Данные: сумма резерва");
            }
            checks.assertEquals(after.usage().size(), 1, "Данные: одна строка использования лимита");
            if (after.usage().size() == 1) {
                var usage = after.usage().getFirst();
                checks.assertEquals(usage.date(), purchase.time().atOffset(ZoneOffset.UTC).toLocalDate().toString(),
                        "Данные: дата лимита в UTC");
                checkAmount(checks, usage.daily(), purchase.amount(), "Данные: дневная сумма");
                checkAmount(checks, usage.monthly(), purchase.amount(), "Данные: месячная сумма");
            }

            Trace trace = observe(smp, evidence, checks, purchase, "след покупки", Duration.ZERO, observed -> {
                assertLogged(observed, purchase, response.field("rrn"), "APPROVED", null);
                assertEvent(observed, RESERVE, response.field("rrn"), purchase.amount());
            });
            checks.assertEquals(trace.events(ROLLBACK).size(), 0, "Асинхронный след: возврат не запрошен");
            checks.assertAll();
        }
    }

    @Test
    public void sc002InsufficientFunds() throws Exception {
        Practice7Support smp = new Practice7Support();
        try (Evidence evidence = new Evidence("SC-002")) {
            SoftAssert checks = new SoftAssert();
            String pan = smp.createCard(evidence, 1_000, 50_000, 500_000);
            Purchase purchase = smp.purchase(pan, 1_500, Instant.now());
            Snapshot before = smp.snapshot(pan);
            evidence.put("before", before);

            HttpResult response = smp.authorize(evidence, "purchase", purchase);
            Snapshot after = smp.snapshot(pan);
            evidence.put("after", after);

            checkDecision(checks, response, purchase, "DECLINED", "51", "INSUFFICIENT_FUNDS");
            checks.assertEquals(after, before, "Данные: отказ по балансу сохраняет баланс, лимиты и резервы");
            observe(smp, evidence, checks, purchase, "след отказа 51", ABSENCE_WINDOW, observed -> {
                assertLogged(observed, purchase, null, "DECLINED", "INSUFFICIENT_FUNDS");
                assertTrue(observed.events(RESERVE).isEmpty(), "Нет уведомления о резерве для отказа 51");
            });
            checks.assertAll();
        }
    }

    @Test
    public void sc003DailyLimitExceeded() throws Exception {
        Practice7Support smp = new Practice7Support();
        try (Evidence evidence = new Evidence("SC-003")) {
            SoftAssert checks = new SoftAssert();
            String pan = smp.createCard(evidence, 10_000, 2_000, 50_000);
            Instant operationTime = Instant.now();
            Purchase seed = smp.purchase(pan, 1_500, operationTime);
            HttpResult seedResponse = smp.authorize(evidence, "seed", seed);
            requireApprovedFixture(seedResponse);
            Snapshot before = smp.snapshot(pan);
            evidence.put("before", before);
            assertEquals(before.usage().size(), 1, "Предусловие: дневной лимит частично использован");

            Purchase attempt = smp.purchase(pan, 750, operationTime);
            HttpResult response = smp.authorize(evidence, "purchase", attempt);
            Snapshot after = smp.snapshot(pan);
            evidence.put("after", after);

            checkDecision(checks, response, attempt, "DECLINED", "61", "EXCEEDS_AMOUNT_LIMIT");
            checks.assertEquals(after, before, "Данные: отказ по лимиту сохраняет состояние после покупки");
            observe(smp, evidence, checks, attempt, "след отказа 61", ABSENCE_WINDOW, observed -> {
                assertLogged(observed, attempt, null, "DECLINED", "EXCEEDS_AMOUNT_LIMIT");
                assertEvent(observed, RESERVE, seedResponse.field("rrn"), seed.amount());
            });
            checks.assertAll();
        }
    }

    @Test
    public void sc004RollbackAndReplay() throws Exception {
        Practice7Support smp = new Practice7Support();
        try (Evidence evidence = new Evidence("SC-004")) {
            SoftAssert checks = new SoftAssert();
            String pan = smp.createCard(evidence, 10_000, 50_000, 500_000);
            Snapshot initial = smp.snapshot(pan);
            evidence.put("initial", initial);
            Purchase purchase = smp.purchase(pan, 1_500, Instant.now());
            HttpResult authorization = smp.authorize(evidence, "purchase", purchase);
            requireApprovedFixture(authorization);
            String rrn = authorization.field("rrn");
            Snapshot before = smp.snapshot(pan);
            evidence.put("before", before);
            checkAmount(checks, before.balance(), 8_500, "Данные: баланс до возврата");

            HttpResult first = smp.rollback(evidence, "rollback", pan, rrn, purchase.amount());
            Snapshot afterFirst = smp.snapshot(pan);
            evidence.put("afterFirst", afterFirst);
            HttpResult repeated = smp.rollback(evidence, "replay", pan, rrn, purchase.amount());
            Snapshot afterReplay = smp.snapshot(pan);
            evidence.put("after", afterReplay);

            checks.assertEquals(first.status(), 200, "Ответ: первый полный возврат");
            checks.assertEquals(first.field("pan"), pan, "Ответ: PAN возвращённой карты");
            checks.assertEquals(repeated.status(), 409, "Ответ: повтор полного возврата");
            checks.assertEquals(afterFirst.balance(), initial.balance(), "Данные: баланс восстановлен");
            checks.assertEquals(afterFirst.usage(), before.usage(), "Данные: карточный возврат сохраняет запись лимита");
            checks.assertEquals(afterFirst.reservations().size(), 1, "Данные: существующий резерв сохранён");
            if (afterFirst.reservations().size() == 1) {
                var reserve = afterFirst.reservations().getFirst();
                checks.assertEquals(reserve.rrn(), rrn, "Данные: исходный RRN резерва");
                checks.assertEquals(reserve.status(), "ROLLED_BACK", "Данные: снятый резерв");
            }
            checks.assertEquals(afterFirst.rollbacks().size(), 1, "Данные: единственный возврат");
            if (afterFirst.rollbacks().size() == 1) {
                var rollback = afterFirst.rollbacks().getFirst();
                checks.assertEquals(rollback.rrn(), rrn, "Данные: RRN возврата");
                checkAmount(checks, rollback.amount(), purchase.amount(), "Данные: сумма возврата");
            }
            checks.assertEquals(afterReplay, afterFirst, "Данные: дубль запроса не изменяет состояние");
            observe(smp, evidence, checks, purchase, "след покупки и одного возврата", ABSENCE_WINDOW, observed -> {
                assertLogged(observed, purchase, rrn, "APPROVED", null);
                assertEvent(observed, RESERVE, rrn, purchase.amount());
                assertEvent(observed, ROLLBACK, rrn, purchase.amount());
            });
            checks.assertAll();
        }
    }

    @Test
    public void sc005PublicationFailure() throws Exception {
        Practice7Support smp = new Practice7Support();
        try (Evidence evidence = new Evidence("SC-005")) {
            SoftAssert checks = new SoftAssert();
            String pan = smp.createCard(evidence, 10_000, 50_000, 500_000);
            Purchase purchase = smp.purchase(pan, 1_500, Instant.now());
            Snapshot before = smp.snapshot(pan);
            evidence.put("before", before);

            HttpResult response;
            try {
                smp.allowSwitchPublication(false);
                evidence.put("fault", "Отключено AMQP-соединение Switch");
                response = smp.authorize(evidence, "purchase", purchase);
            } finally {
                smp.allowSwitchPublication(true);
                evidence.put("publisherRestored", true);
            }
            Snapshot after = smp.snapshot(pan);
            evidence.put("after", after);

            checkDecision(checks, response, purchase, "DECLINED", "96", "System error");
            checks.assertEquals(after.balance(), before.balance(), "Данные: компенсация восстановила баланс");
            checks.assertEquals(after.reservations().size(), 1, "Данные: сохранён след исходного резерва");
            checks.assertEquals(after.rollbacks().size(), 1, "Данные: произведён один возврат");
            String rrn = after.reservations().isEmpty() ? null : after.reservations().getFirst().rrn();
            if (after.reservations().size() == 1) {
                checks.assertEquals(after.reservations().getFirst().status(), "ROLLED_BACK", "Данные: резерв снят");
            }
            if (after.rollbacks().size() == 1) {
                var rollback = after.rollbacks().getFirst();
                checks.assertEquals(rollback.rrn(), rrn, "Данные: компенсация по исходному RRN");
                checkAmount(checks, rollback.amount(), purchase.amount(), "Данные: сумма компенсации");
            }
            observe(smp, evidence, checks, purchase, "след отказа публикации после восстановления",
                    ABSENCE_WINDOW, observed -> {
                        assertTrue(observed.loggerResults().isEmpty(), "Gateway: запись по STAN отсутствует");
                        assertTrue(observed.storedTransactions().isEmpty(), "Logger: запись по STAN отсутствует");
                        assertEvent(observed, RESERVE, rrn, purchase.amount());
                        assertEvent(observed, ROLLBACK, rrn, purchase.amount());
                    });
            checks.assertAll();
        }
    }

    private static void requireApprovedFixture(HttpResult response) {
        assertEquals(response.status(), 200, "Предусловие: ответ на подготовительную покупку");
        assertEquals(response.field("responseCode"), "00", "Предусловие: подготовительная покупка одобрена");
        assertTrue(response.field("rrn") != null && response.field("rrn").matches("\\d{12}"),
                "Предусловие: получен RRN подготовительной покупки");
    }

    private static void checkDecision(SoftAssert checks, HttpResult response, Purchase purchase,
                                      String status, String code, String reason) {
        checks.assertEquals(response.status(), 200, "Ответ: HTTP-статус авторизации");
        checks.assertEquals(response.field("status"), status, "Ответ: статус операции");
        checks.assertEquals(response.field("responseCode"), code, "Ответ: код решения");
        checks.assertEquals(response.field("stan"), purchase.stan(), "Ответ: STAN запроса");
        checks.assertEquals(response.field("declineReason"), reason, "Ответ: причина решения");
        if ("APPROVED".equals(status)) {
            String rrn = response.field("rrn");
            String authCode = response.field("authCode");
            checks.assertTrue(rrn != null && rrn.matches("\\d{12}"), "Ответ: валидный RRN");
            checks.assertTrue(authCode != null && authCode.matches("[A-Z0-9]{6}"), "Ответ: валидный код авторизации");
        } else {
            checks.assertNull(response.field("rrn"), "Ответ: RRN при отказе");
            checks.assertNull(response.field("authCode"), "Ответ: authCode при отказе");
        }
    }

    private static void checkAmount(SoftAssert checks, BigDecimal actual, long expected, String description) {
        checks.assertTrue(actual != null && actual.compareTo(BigDecimal.valueOf(expected)) == 0,
                description + " — ожидалось " + expected + ", получено " + actual);
    }

    private static Trace observe(Practice7Support smp, Evidence evidence, SoftAssert checks, Purchase purchase,
                                 String purpose, Duration stableFor, Consumer<Trace> expectation) {
        AtomicReference<Trace> lastObservation = new AtomicReference<>(new Trace(List.of(), List.of(), List.of()));
        ConditionFactory condition = await(purpose).pollInterval(POLL).atMost(ARRIVAL_TIMEOUT);
        try {
            condition.during(stableFor).untilAsserted(() -> {
                Trace current = smp.trace(purchase);
                lastObservation.set(current);
                expectation.accept(current);
            });
        } catch (ConditionTimeoutException exception) {
            checks.fail("Асинхронный след: " + purpose + ". " + exception.getMessage(), exception);
        } finally {
            evidence.put("trace", lastObservation.get());
        }
        return lastObservation.get();
    }

    private static void assertLogged(Trace trace, Purchase purchase, String rrn, String status, String reason) {
        assertEquals(trace.loggerResults().size(), 1, "Публичный поиск: ровно одна запись по STAN");
        var found = trace.loggerResults().getFirst();
        assertEquals(found.path("pan").asText(), purchase.pan(), "Публичный поиск: PAN");
        assertEquals(found.path("rrn").asText(null), rrn, "Публичный поиск: RRN");
        assertEquals(found.path("status").asText(), status, "Публичный поиск: статус");
        assertEquals(trace.storedTransactions().size(), 1, "БД Logger: ровно одна запись по STAN");
        var stored = trace.storedTransactions().getFirst();
        assertEquals(stored.rrn(), rrn, "БД Logger: RRN");
        assertEquals(stored.status(), status, "БД Logger: статус");
        assertEquals(stored.reason(), reason, "БД Logger: причина отказа");
        assertEquals(stored.amount().compareTo(BigDecimal.valueOf(purchase.amount())), 0, "БД Logger: сумма");
    }

    private static void assertEvent(Trace trace, String event, String rrn, long amount) {
        var events = trace.events(event);
        assertEquals(events.size(), 1, "Notification Service: одно событие " + event);
        var match = events.getFirst();
        assertTrue(rrn != null && Objects.equals(match.rrn(), rrn), "Notification Service: RRN события " + event);
        assertEquals(match.payload().path("amount").asLong(), amount, "Notification Service: сумма события " + event);
    }

    public static final class ExecutionOrder implements IMethodInterceptor {
        @Override
        public List<IMethodInstance> intercept(List<IMethodInstance> methods, ITestContext context) {
            var ordered = new ArrayList<>(methods);
            Comparator<IMethodInstance> byName = Comparator.comparing(method -> method.getMethod().getMethodName());
            ordered.sort("reverse".equals(System.getenv("PRACTICE7_ORDER")) ? byName.reversed() : byName);
            return ordered;
        }
    }
}
