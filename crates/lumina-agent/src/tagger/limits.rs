use reqwest::{Response, header::RETRY_AFTER};
use serde::Serialize;
use serde_json::Value;
use std::time::SystemTime;

/// A 429 may describe a short rolling window or a quota that cannot recover
/// during this batch. Never return gateway payloads or credentials to the UI.
#[derive(Debug, Serialize)]
pub struct RateLimit {
    pub retry_after_secs: Option<u64>,
    pub requests_per_minute: Option<u64>,
    pub message: &'static str,
}

impl std::fmt::Display for RateLimit {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "HTTP 429 · {}", self.message)
    }
}

impl std::error::Error for RateLimit {}

fn seconds(text: &str) -> Option<u64> {
    let n: f64 = text.trim().trim_end_matches('s').parse().ok()?;
    (n.is_finite() && n >= 0.0).then(|| n.ceil() as u64)
}

impl RateLimit {
    pub(super) async fn read(mut response: Response) -> Self {
        let delay = response
            .headers()
            .get(RETRY_AFTER)
            .and_then(|v| v.to_str().ok())
            .and_then(|v| {
                seconds(v).or_else(|| {
                    let delta = httpdate::parse_http_date(v)
                        .ok()?
                        .duration_since(SystemTime::now())
                        .ok()?;
                    Some(delta.as_secs() + u64::from(delta.subsec_nanos() != 0))
                })
            });
        let mut body = Vec::new();
        while let Ok(Some(chunk)) = response.chunk().await {
            if body.len() + chunk.len() > 64 * 1024 {
                break;
            }
            body.extend_from_slice(&chunk);
        }
        Self::parse(delay, &String::from_utf8_lossy(&body))
    }

    fn parse(mut delay: Option<u64>, body: &str) -> Self {
        let json: Value = serde_json::from_str(body).unwrap_or_default();
        let error = json.get("error").unwrap_or(&json);
        let mut rpm = None;
        let mut blocked = false;
        for item in error["details"].as_array().into_iter().flatten() {
            delay = delay.max(item["retryDelay"].as_str().and_then(seconds));
            for violation in item["violations"].as_array().into_iter().flatten() {
                let key = violation["quotaId"]
                    .as_str()
                    .unwrap_or_default()
                    .to_ascii_lowercase();
                let value = &violation["quotaValue"];
                let limit = value.as_u64().or_else(|| value.as_str()?.parse().ok());
                blocked |= key.contains("perday") || limit == Some(0);
                if key.contains("requestsperminute") {
                    rpm = limit.filter(|n| *n > 0);
                }
            }
        }
        let lower = body.to_ascii_lowercase();
        blocked |= [
            "insufficient_quota",
            "billing_hard_limit_reached",
            "per_day",
            "per day",
            "daily quota",
            "limit: 0,",
            "limit: 0\n",
            "余额不足",
            "每日配额",
        ]
        .iter()
        .any(|word| lower.contains(word));
        if let Some((_, rest)) = lower.split_once("retry in ") {
            delay = delay.max(rest.split_once('s').and_then(|(n, _)| seconds(n)));
        }
        Self {
            retry_after_secs: (!blocked).then_some(delay.unwrap_or(60).max(1)),
            requests_per_minute: rpm,
            message: if blocked {
                "模型可用额度已用尽，请在额度恢复或切换模型后重试"
            } else {
                "模型请求过于频繁，请稍后重试"
            },
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn gemini_minute_quota_is_recoverable_even_with_billing_text() {
        let mut err = json!({"error": {
            "message":"You exceeded your current quota, please check your plan and billing details.",
            "details":[{"violations":[{"quotaId":"GenerateRequestsPerMinutePerProjectPerModel-FreeTier","quotaValue":"15"}]},
                       {"retryDelay":"12.3s"}]
        }});
        let limit = RateLimit::parse(None, &err.to_string());
        assert_eq!(
            (limit.retry_after_secs, limit.requests_per_minute),
            (Some(13), Some(15))
        );
        assert_eq!(
            RateLimit::parse(Some(15), &err.to_string()).retry_after_secs,
            Some(15)
        );
        err["error"]["details"][0]["violations"][0]["quotaId"] =
            json!("GenerateRequestsPerDayPerProjectPerModel-FreeTier");
        assert_eq!(
            RateLimit::parse(Some(5), &err.to_string()).retry_after_secs,
            None
        );
        assert_eq!(
            RateLimit::parse(None, "insufficient_quota").retry_after_secs,
            None
        );
        assert_eq!(
            RateLimit::parse(None, "Please retry in 9.6s.").retry_after_secs,
            Some(10)
        );
    }
}
