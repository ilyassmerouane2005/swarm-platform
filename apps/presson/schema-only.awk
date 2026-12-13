# schema-only.awk - prints PressOn.sql without its rows.
# Each "INSERT INTO ..." statement is skipped up to the line that ends it with ");".
# phpMyAdmin writes one row per line, so ");" at the end of a line ends the statement.
/^INSERT INTO / { skip = 1 }
skip { if ($0 ~ /\);[ \t\r]*$/) skip = 0; next }
{ print }
