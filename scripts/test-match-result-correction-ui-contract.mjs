import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

const ui = readFileSync(
  'frontend-contract/src/app/features/matches/pages/result/match-result.component.ts',
  'utf8',
);
const api = readFileSync(
  'src/main/java/com/cricket/platform/match/MatchResultController.java',
  'utf8',
);
const resultService = readFileSync(
  'src/main/java/com/cricket/platform/match/MatchResultService.java',
  'utf8',
);

for (const [label, source, tokens] of [
  ['frontend', ui, [
    '${API_BASE_URL}/matches/${id}/result/history',
    'this.http.patch<unknown>(url, payload)',
    'expectedVersion: this.resultVersion',
    'reason,',
    'error.status === 409',
    'previousVersion: number',
    'newVersion: number',
    'actor: string',
  ]],
  ['backend', api, [
    '@PatchMapping("/{matchId}/result")',
    '@GetMapping("/{matchId}/result/history")',
    'scoringAccess.requireMatchManager(matchId, authentication)',
    '@NotBlank @Size(min = 10, max = 500) String reason',
  ]],
]) {
  for (const token of tokens) {
    assert.ok(
      source.includes(token),
      `Missing ${label} correction integration contract: ${token}`,
    );
  }
}

for (const token of ['m.result_version', 'int resultVersion']) {
  assert.ok(resultService.includes(token), `Missing backend result-version contract: ${token}`);
}

console.log('Frontend/backend match-result correction integration contract passed.');
