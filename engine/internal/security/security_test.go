package security

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestRedactorMasksSecrets(t *testing.T) {
	r := NewRedactor()
	r.Register("my_ultra_secret_token")

	cases := []struct {
		in   string
		want string
	}{
		{
			in:   "failed connecting to postgres://alice:s3cr3t!@db.example.com:5432/app",
			want: "failed connecting to postgres://alice:***@db.example.com:5432/app",
		},
		{
			in:   "failed connecting to postgres://alice:p@ss@word#1@myazure.postgres.database.azure.com:5432/app",
			want: "failed connecting to postgres://alice:***@myazure.postgres.database.azure.com:5432/app",
		},
		{
			in:   "failed connecting to postgres://alice@myazure:p@ss@myazure.postgres.database.azure.com:5432/app",
			want: "failed connecting to postgres://alice@myazure:***@myazure.postgres.database.azure.com:5432/app",
		},
		{
			in:   "host=localhost user=bob password='p@ss word' dbname=test",
			want: "host=localhost user=bob password=*** dbname=test",
		},
		{
			in:   "token was my_ultra_secret_token in response",
			want: "token was *** in response",
		},
	}

	for _, tc := range cases {
		got := r.Redact(tc.in)
		if got != tc.want {
			t.Errorf("Redact(%q) = %q, want %q", tc.in, got, tc.want)
		}
	}
}

func TestSecretRefUnmarshalAndResolve(t *testing.T) {
	r := NewRedactor()
	t.Setenv("QAERO_TEST_SECRET_VAR", "env_secret_value")

	var fromEnv SecretRef
	if err := json.Unmarshal([]byte(`{"env":"QAERO_TEST_SECRET_VAR"}`), &fromEnv); err != nil {
		t.Fatalf("unmarshal env ref: %v", err)
	}
	got, err := fromEnv.Resolve(r)
	if err != nil || got != "env_secret_value" {
		t.Fatalf("Resolve(env) = (%q, %v), want (env_secret_value, nil)", got, err)
	}
	if strings.Contains(r.Redact("leaked env_secret_value!"), "env_secret_value") {
		t.Fatalf("resolved secret was not registered with redactor")
	}

	var plain SecretRef
	if err := json.Unmarshal([]byte(`"inline_pass"`), &plain); err != nil {
		t.Fatalf("unmarshal plain ref: %v", err)
	}
	got2, err := plain.Resolve(r)
	if err != nil || got2 != "inline_pass" {
		t.Fatalf("Resolve(plain) = (%q, %v)", got2, err)
	}

	var missing SecretRef
	_ = json.Unmarshal([]byte(`{"env":"QAERO_DEFINITELY_MISSING_VAR_XYZ"}`), &missing)
	if _, err := missing.Resolve(r); err == nil {
		t.Fatal("expected error for unset env var")
	}
}

func TestQuoteIdentAndQualified(t *testing.T) {
	q, err := QuoteIdent(`users`)
	if err != nil || q != `"users"` {
		t.Fatalf("QuoteIdent(users) = (%q, %v)", q, err)
	}

	// Malicious identifier with embedded quotes must be safely escaped.
	malicious := `users"; DROP TABLE secrets; --`
	q, err = QuoteIdent(malicious)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if q != `"users""; DROP TABLE secrets; --"` {
		t.Fatalf("unexpected quoted form: %s", q)
	}

	if _, err := QuoteIdent("bad\x00ident"); err == nil {
		t.Fatal("expected NUL byte rejection")
	}

	qual, err := QuoteQualified("public", "order items")
	if err != nil || qual != `"public"."order items"` {
		t.Fatalf("QuoteQualified = (%q, %v)", qual, err)
	}
}
