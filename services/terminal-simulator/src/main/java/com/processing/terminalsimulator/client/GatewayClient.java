package com.processing.terminalsimulator.client;

import com.processing.common.dto.authorization.AuthorizationRequest;
import com.processing.common.dto.authorization.AuthorizationResponse;
import com.processing.common.dto.cardmanagement.CardModel;
import com.processing.common.dto.cardmanagement.CardModelStatus;
import com.processing.common.dto.cardmanagement.GetCardsResponse;
import lombok.extern.slf4j.Slf4j;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Component;
import org.springframework.web.client.RestClient;
import org.springframework.web.client.RestClientResponseException;
import org.springframework.web.util.UriComponentsBuilder;

import java.util.List;
import java.util.concurrent.TimeUnit;

@Slf4j
@Component
public class GatewayClient {
    private final RestClient rest;
    private final String gatewayUrl;
    private final String cardManagementUrl;
    private final boolean loadReporting;

    public GatewayClient(RestClient rest,
                         @Value("${gateway.url}") String gatewayUrl,
                         @Value("${gateway.card-management-url}") String cardManagementUrl,
                         @Value("${simulator.load-reporting:false}") boolean loadReporting) {
        this.rest = rest;
        this.gatewayUrl = gatewayUrl;
        this.cardManagementUrl = cardManagementUrl;
        this.loadReporting = loadReporting;
    }

    public AuthorizationResponse sendToGateway(AuthorizationRequest tx) {
        var result = rest.post().uri(gatewayUrl + "/api/transactions").body(tx).retrieve();
        if (!loadReporting) {
            return result.body(AuthorizationResponse.class);
        }

        long sentMillis = System.currentTimeMillis();
        long startedNanos = System.nanoTime();
        int status = 0;
        String outcome = "TRANSPORT_ERROR";
        try {
            var response = result.toEntity(AuthorizationResponse.class);
            status = response.getStatusCode().value();
            AuthorizationResponse body = response.getBody();
            outcome = body == null || body.responseCode() == null ? "NO_RESPONSE_CODE" : body.responseCode();
            return body;
        } catch (RestClientResponseException exception) {
            status = exception.getStatusCode().value();
            outcome = "HTTP_ERROR";
            throw exception;
        } finally {
            long elapsedMicros = TimeUnit.NANOSECONDS.toMicros(System.nanoTime() - startedNanos);
            log.info("load_http sent_ms={} elapsed_us={} terminal={} stan={} status={} outcome={}",
                    sentMillis, elapsedMicros, tx.terminalId(), tx.stan(), status, outcome);
        }
    }

    public void reportSkippedLoadRequest() {
        if (loadReporting) {
            log.info("load_skip at_ms={} reason=CIRCUIT_OPEN", System.currentTimeMillis());
        }
    }

    public List<CardModel> getCardsFromCardManager(CardModelStatus status, int amount) {
        String url = cardManagementUrl + "/api/cards";
        String fullUrl = UriComponentsBuilder.fromUriString(url)
                .queryParam("status", status)
                .queryParam("limit", amount != 0 ? amount : null)
                .build()
                .toUriString();
        GetCardsResponse resp = rest.get().uri(fullUrl).retrieve().body(GetCardsResponse.class);
        if (resp == null || resp.total() == 0 || resp.cards().isEmpty()) {
            throw new IllegalStateException("No " + status + " cards available");
        }
        return resp.cards();
    }

}
