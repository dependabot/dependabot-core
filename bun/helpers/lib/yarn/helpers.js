// Matches a yarn lockfile entry key, correctly handling:
// - scoped packages:           @scope/name@requirement
// - unscoped packages:         name@requirement
// - git URLs with credentials: name@https://token@host/path (@ preserved in requirement)
const LOCKFILE_ENTRY_REGEX = /^(@[^@]+|[^@]+)@(.*)$/;

module.exports = {
  LOCKFILE_ENTRY_REGEX,
};
