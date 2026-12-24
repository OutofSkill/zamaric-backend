// Eigene Dateien
import { isApprovedPayload } from "../src/token_approval.js";

const printLine = typeof print === "function" ? print : console.log; // Ausgabe in jsc oder Node

const testCases = [ // Name, Token-Payload und erwartete Freischaltung je Testfall
  ["approved claim", { role: "authenticated", app_metadata: { provider: "email", is_approved: true } }, true],
  ["claim false", { role: "authenticated", app_metadata: { provider: "email", is_approved: false } }, false],
  ["token issued before the hook has no claim", { role: "authenticated", app_metadata: { provider: "email" } }, false],
  ["missing app_metadata", { role: "authenticated" }, false],
  ["app_metadata null", { app_metadata: null }, false],
  ["app_metadata as text", { app_metadata: "is_approved" }, false],
  ["claim as text", { app_metadata: { is_approved: "true" } }, false],
  ["claim as number", { app_metadata: { is_approved: 1 } }, false],
  ["claim in user_metadata does not count", { user_metadata: { is_approved: true } }, false],
  ["claim at top level does not count", { is_approved: true }, false],
];

runTests();

function runTests() {
  const failedNames = [];
  for (const [name, payload, isExpectedApproved] of testCases) {
    const isApproved = isApprovedPayload(payload);
    if (isApproved === isExpectedApproved) {
      printLine(`ok   ${name}`);
    } else {
      failedNames.push(name);
      printLine(`FAIL ${name}: erwartet ${isExpectedApproved}, bekommen ${isApproved}`);
    }
  }
  printLine(`${testCases.length - failedNames.length}/${testCases.length} Tests grün`);
  if (failedNames.length > 0) throw new Error(`${failedNames.length} Tests fehlgeschlagen`);
}
