package com.cricket.platform.scoring;

import java.util.UUID;

/**
 * Application event raised after a scoring mutation has been persisted and projected.
 * The transaction listener publishes the authoritative score only after commit.
 * eventVersion identifies the delivery-event stream revision; stateVersion captures
 * the exact committed innings projection revision used for broadcast ordering.
 */
public record LiveScoreCommittedEvent(
        UUID inningsId,
        UUID eventId,
        long sequenceNo,
        int eventVersion,
        long stateVersion,
        String eventType
) {}
