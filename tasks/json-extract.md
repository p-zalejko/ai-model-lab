---
max_tokens: 300
expect: "email"\s*:\s*"anna\.nowak@example\.com"
system: You extract data. Reply with a single JSON object and nothing else.
---
Extract name, email, city and order_total (number) from this message:

"Hi, this is Anna Nowak from Kraków. Please send the invoice for my order (total 1 249,50 PLN) to anna.nowak@example.com. Thanks!"
