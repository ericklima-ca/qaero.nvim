package profiles

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestParseDatabricksJDBC(t *testing.T) {
	raw := "jdbc:databricks://adb.example.com:443/old;httpPath=/sql/1.0/warehouses/abc123;" +
		"ConnCatalog=analytics;ConnSchema=reporting%20daily;AuthMech=3;PWD={private;ConnCatalog=ignored};OAuth2Secret=secret"
	parsed, password, err := ParseConnectionURL(raw, nil)
	if err != nil {
		t.Fatal(err)
	}
	if parsed.Driver != "databricks" || parsed.Host != "adb.example.com" || parsed.Port != 443 ||
		parsed.HTTPPath != "/sql/1.0/warehouses/abc123" || parsed.Catalog != "analytics" || parsed.Schema != "reporting daily" {
		t.Fatalf("unexpected imported fields: %+v", parsed)
	}
	wire, _ := json.Marshal(parsed)
	if password != "" || strings.Contains(string(wire), "private") || strings.Contains(string(wire), "secret") {
		t.Fatal("JDBC credentials escaped the importer")
	}
}

func TestParseDatabricksJDBCInvalid(t *testing.T) {
	for _, raw := range []string{
		"jdbc:databricks://host.example;PWD=secret",
		"jdbc:databricks://host.example:0;httpPath=/sql/1.0/warehouses/abc",
		"jdbc:databricks://user:secret@host.example;httpPath=/sql/1.0/warehouses/abc",
		"jdbc:databricks://host.example;httpPath=/sql/1.0/warehouses/abc?token=secret",
		"jdbc:databricks://host.example;httpPath=/sql/1.0/warehouses/abc?o=123&token=secret",
		"jdbc:databricks://host.example;httpPath=/sql/1.0/warehouses/abc?o=bad",
		"jdbc:databricks://host.example;httpPath=/sql/protocolv1/o/1/cluster",
	} {
		_, _, err := ParseConnectionURL(raw, nil)
		if err == nil || strings.Contains(err.Error(), "secret") {
			t.Fatal("expected a credential-free validation error")
		}
	}
}

func TestDatabricksWarehousePathWithWorkspaceRouting(t *testing.T) {
	const path = "/sql/1.0/warehouses/abc123?o=1234567890123456"
	profile := Profile{Host: "analytics.azuredatabricks.net", HTTPPath: strings.TrimPrefix(path, "/")}
	_, _, got, err := profile.DatabricksEndpoint()
	if err != nil || got != path {
		t.Fatalf("manual path = %q, %v, want %q", got, err, path)
	}
	parsed, _, err := ParseConnectionURL("jdbc:databricks://"+profile.Host+":443;httpPath="+path, nil)
	if err != nil {
		t.Fatal(err)
	}
	if parsed.HTTPPath != path {
		t.Fatalf("imported path = %q, want %q", parsed.HTTPPath, path)
	}
}
