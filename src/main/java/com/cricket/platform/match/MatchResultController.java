package com.cricket.platform.match;

import com.cricket.platform.scoring.ScoringAccess;
import jakarta.validation.Valid;
import jakarta.validation.constraints.Min;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.Size;
import org.springframework.security.core.Authentication;
import org.springframework.web.bind.annotation.*;

import java.util.List;
import java.util.UUID;

@RestController
@RequestMapping("/api/matches")
public class MatchResultController {
    private final MatchResultService matchResultService;
    private final MatchResultCorrectionService correctionService;
    private final ScoringAccess scoringAccess;

    public MatchResultController(
            MatchResultService matchResultService,
            MatchResultCorrectionService correctionService,
            ScoringAccess scoringAccess) {
        this.matchResultService = matchResultService;
        this.correctionService = correctionService;
        this.scoringAccess = scoringAccess;
    }

    @GetMapping("/{matchId}/result")
    public MatchResultService.Result result(
            @PathVariable UUID matchId,
            Authentication authentication) {
        scoringAccess.requireMatchManager(matchId, authentication);
        return matchResultService.execute(matchId);
    }

    @PatchMapping("/{matchId}/result")
    public MatchResultCorrectionService.CorrectionResult correctResult(
            @PathVariable UUID matchId,
            @Valid @RequestBody CorrectionRequest request,
            Authentication authentication) {
        scoringAccess.requireMatchManager(matchId, authentication);
        return correctionService.correct(matchId, new MatchResultCorrectionService.CorrectionRequest(
                request.expectedVersion(), request.resultType(), request.winningTeamId(),
                request.resultMargin(), request.resultText(), request.reason()), authentication.getName());
    }

    @GetMapping("/{matchId}/result/history")
    public List<MatchResultCorrectionService.CorrectionRecord> resultHistory(
            @PathVariable UUID matchId,
            Authentication authentication) {
        scoringAccess.requireMatchManager(matchId, authentication);
        return correctionService.history(matchId);
    }

    public record CorrectionRequest(
            @Min(0) int expectedVersion,
            @NotBlank @Size(max = 30) String resultType,
            UUID winningTeamId,
            @Min(0) int resultMargin,
            @NotBlank @Size(max = 255) String resultText,
            @NotBlank @Size(min = 10, max = 500) String reason
    ) {}
}
