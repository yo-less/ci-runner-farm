<?php
require_once __DIR__ . '/arcon-branding.php';

$bytes = @file_get_contents(CRF_BRANDING_DIR . '/arcon-logo-upload', false, null, 0, CRF_BRANDING_LIMIT + 1);
$type = is_string($bytes) ? crf_branding_logo_type($bytes) : null;
if (!$type) {
    http_response_code(404);
    exit;
}
$tag = '"' . hash('sha256', $bytes) . '"';
header('Cache-Control: private, no-cache');
header('ETag: ' . $tag);
header('X-Content-Type-Options: nosniff');
if (($_SERVER['HTTP_IF_NONE_MATCH'] ?? '') === $tag) {
    http_response_code(304);
    exit;
}
header('Content-Type: ' . $type);
header('Content-Length: ' . strlen($bytes));
echo $bytes;
