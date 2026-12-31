# Заголовок входа к MCP обращений для субагента feedback-analyst (headersHelper).
# Ключ берётся из переменной окружения и в git не попадает.
$key = $env:SMARTCLOUD_FEEDBACK_KEY
if (-not $key) { $key = [Environment]::GetEnvironmentVariable('SMARTCLOUD_FEEDBACK_KEY', 'User') }
if (-not $key) {
    [Console]::Error.WriteLine('SMARTCLOUD_FEEDBACK_KEY is not set')
    exit 1
}
@{ Authorization = "Bearer $key" } | ConvertTo-Json -Compress
