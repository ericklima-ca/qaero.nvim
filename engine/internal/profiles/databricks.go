package profiles

import (
	"fmt"
	"net/url"
	"regexp"
	"strconv"
	"strings"
)

var (
	workspaceHostname = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9.-]*[a-zA-Z0-9]$`)
	warehousePath     = regexp.MustCompile(`^/sql/1\.0/warehouses/[a-zA-Z0-9_-]+(?:\?o=[0-9]+)?$`)
)

// DatabricksEndpoint validates a workspace host and SQL warehouse HTTP path.
func (p Profile) DatabricksEndpoint() (host string, port int, path string, err error) {
	host = strings.ToLower(strings.TrimSpace(p.Host))
	if !workspaceHostname.MatchString(host) {
		return "", 0, "", fmt.Errorf("Databricks requires a server hostname without a scheme or path")
	}
	port = p.Port
	if port == 0 {
		port = 443
	}
	if port < 1 || port > 65535 {
		return "", 0, "", fmt.Errorf("Databricks port must be between 1 and 65535")
	}
	path = "/" + strings.TrimPrefix(strings.TrimSpace(p.HTTPPath), "/")
	if !warehousePath.MatchString(path) {
		return "", 0, "", fmt.Errorf("invalid Databricks SQL warehouse HTTP path")
	}
	return host, port, path, nil
}

func parseDatabricksJDBC(raw string) (*ParsedURL, error) {
	endpoint, properties, _ := strings.Cut(raw, ";")
	prefix, target, _ := strings.Cut(endpoint, "://")
	if !strings.EqualFold(prefix, "jdbc:databricks") && !strings.EqualFold(prefix, "jdbc:spark") {
		return nil, fmt.Errorf("expected a Databricks SQL warehouse JDBC URL")
	}
	u, err := url.Parse("https://" + target)
	if err != nil || u.User != nil || u.ForceQuery || u.RawQuery != "" || u.Fragment != "" {
		return nil, fmt.Errorf("invalid Databricks JDBC endpoint")
	}
	profile := Profile{Host: u.Hostname(), Schema: strings.TrimPrefix(u.Path, "/")}
	if port := u.Port(); port != "" {
		profile.Port, err = strconv.Atoi(port)
		if err != nil || profile.Port == 0 {
			return nil, fmt.Errorf("invalid Databricks JDBC port")
		}
	}
	for properties != "" {
		part, remaining, _ := strings.Cut(properties, ";")
		key, value, ok := strings.Cut(part, "=")
		key = strings.ToLower(strings.TrimSpace(key))
		value = strings.TrimSpace(value)
		if strings.HasPrefix(value, "{") {
			// JDBC braces allow semicolons inside a property, including passwords.
			_, tail, _ := strings.Cut(properties, "=")
			braced, rest, found := strings.Cut(strings.TrimSpace(tail)[1:], "}")
			rest = strings.TrimSpace(rest)
			if !found || (rest != "" && !strings.HasPrefix(rest, ";")) {
				return nil, fmt.Errorf("invalid Databricks JDBC property")
			}
			value, remaining = braced, strings.TrimPrefix(rest, ";")
		}
		properties = remaining
		if !ok {
			if strings.TrimSpace(part) == "" {
				continue
			}
			return nil, fmt.Errorf("invalid Databricks JDBC property")
		}

		switch key {
		case "httppath", "conncatalog", "catalog", "connschema", "schema":
			value, err = url.PathUnescape(value)
			if err != nil || strings.ContainsAny(value, "\r\n\x00") {
				return nil, fmt.Errorf("invalid Databricks JDBC connection property")
			}
		default:
			continue
		}
		switch key {
		case "httppath":
			profile.HTTPPath = value
		case "catalog", "conncatalog":
			profile.Catalog = value
		case "schema", "connschema":
			profile.Schema = value
		}
	}
	host, port, path, err := profile.DatabricksEndpoint()
	if err != nil {
		return nil, err
	}
	return &ParsedURL{
		Driver: "databricks", Host: host, Port: port, HTTPPath: path,
		Catalog: profile.Catalog, Schema: profile.Schema, Suggested: "databricks",
	}, nil
}
