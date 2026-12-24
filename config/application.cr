# No need to change defaults.

# The secret signing session cookies. WIKI_SECRET in the environment
# overrides; otherwise a secret is generated on first boot and persisted
# under meta/, so sessions survive restarts.
private def fluence_session_secret : String
  if secret = ENV["WIKI_SECRET"]?.presence
    return secret
  end
  path = File.join(Fluence::OPTIONS.metadir, "secret")
  if File.exists?(path) && (secret = File.read(path).strip.presence)
    return secret
  end
  secret = Random::Secure.base64(64)
  File.write(path, secret, perm: 0o600)
  secret
end

Kemal::Session.config do |config|
  config.cookie_name = "session_id"
  config.secret = fluence_session_secret
  config.secure = Fluence::OPTIONS.secure_cookies

  # Used by kemal-session
  config.gc_interval = 2.minutes # 2 minutes
end

# Nothing in Fluence is meant to be embedded in another site; refusing to
# be framed prevents clickjacking of the editor and the admin pages.
before_all do |env|
  env.response.headers["X-Frame-Options"] = "DENY"
  env.response.headers["Content-Security-Policy"] = "frame-ancestors 'none'"
end

# Errors that reach here are answered with their status rather than as an
# internal error (500).
{% for status in [403, 404, 409] %}
  error Fluence::Error{{ status }} do |env, err|
    env.response.status_code = {{ status }}
    env.response.content_type = "text/plain; charset=utf-8"
    err.message.to_s
  end
{% end %}

# Every state-changing request must carry the session's CSRF token (see
# `Fluence::CSRF`); forms include it as a hidden field, base.js sends it
# in a header.
use Fluence::CSRF.new
