// Jest 29.7's JSON says when a test file started, not when its first test did. This writes the
// first test's start (epoch ms) to $FIRST_TEST_OUT.
const { writeFileSync } = require('node:fs');

module.exports = class FirstTestReporter {
  onTestCaseStart(_test, info) {
    if (!this.seen) {
      this.seen = true;
      writeFileSync(process.env.FIRST_TEST_OUT, `${info.startedAt ?? Date.now()}\n`);
    }
  }
};
