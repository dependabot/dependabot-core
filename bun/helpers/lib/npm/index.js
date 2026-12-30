const vulnerabilityAuditor = require("./vulnerability-auditor");

module.exports = {
  vulnerabilityAuditor: vulnerabilityAuditor.findVulnerableDependencies,
};
