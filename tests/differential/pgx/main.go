// Runs the cases as the Scheme driver does, and writes them in the same form.
package main

import (
	"bufio"
	"context"
	"encoding/hex"
	"errors"
	"fmt"
	"log"
	"os"
	"strings"

	"github.com/jackc/pgx/v5/pgconn"
)

func hexOf(s string) string { return hex.EncodeToString([]byte(s)) }

func optional(s string) string {
	if s == "" {
		return "~"
	}
	return hexOf(s)
}

func number(n int32) string {
	if n == 0 {
		return "~"
	}
	return hexOf(fmt.Sprint(n))
}

func text(h string) []byte {
	if h == "~" {
		return nil
	}
	b, err := hex.DecodeString(h)
	if err != nil {
		log.Fatal(err)
	}
	return b
}

func main() {
	ctx := context.Background()
	conn, err := pgconn.Connect(ctx, os.Args[3])
	if err != nil {
		log.Fatal(err)
	}
	in, err := os.Open(os.Args[1])
	if err != nil {
		log.Fatal(err)
	}
	file, err := os.Create(os.Args[2])
	if err != nil {
		log.Fatal(err)
	}
	out := bufio.NewWriter(file)
	line := func(kind string, fields []string) {
		fmt.Fprintln(out, strings.Join(append([]string{kind}, fields...), "\t"))
	}
	execute := func(sql string) {
		if _, err := conn.Exec(ctx, sql).ReadAll(); err != nil {
			log.Fatal(err)
		}
	}

	lines := bufio.NewScanner(in)
	lines.Buffer(nil, 1<<26)
	for lines.Scan() {
		fields := strings.Split(lines.Text(), "\t")
		var values [][]byte
		for _, f := range fields[1:] {
			values = append(values, text(f))
		}
		execute("begin")
		reader := conn.ExecParams(ctx, string(text(fields[0])), values, nil, nil, nil)
		columns := []string{}
		for _, d := range reader.FieldDescriptions() {
			columns = append(columns, fmt.Sprintf("%s:%d:%d:%d:%d", hexOf(d.Name), d.DataTypeOID, d.TypeModifier, d.TableOID, d.TableAttributeNumber))
		}
		rows := [][]string{}
		for reader.NextRow() {
			row := []string{}
			for _, v := range reader.Values() {
				if v == nil {
					row = append(row, "~")
				} else {
					row = append(row, hex.EncodeToString(v))
				}
			}
			rows = append(rows, row)
		}
		tag, err := reader.Close()
		var e *pgconn.PgError
		if errors.As(err, &e) {
			line("error", []string{optional(e.SeverityUnlocalized), optional(e.Code), optional(e.Message), optional(e.Detail),
				optional(e.Hint), number(e.Position), number(e.InternalPosition), optional(e.InternalQuery), optional(e.Where),
				optional(e.SchemaName), optional(e.TableName), optional(e.ColumnName), optional(e.DataTypeName),
				optional(e.ConstraintName), optional(e.File), number(e.Line), optional(e.Routine)})
		} else if err != nil {
			log.Fatal(err)
		} else {
			line("columns", columns)
			for _, row := range rows {
				line("row", row)
			}
			line("tag", []string{hexOf(tag.String())})
		}
		execute("rollback")
		fmt.Fprintln(out, "end")
	}
	if err := out.Flush(); err != nil {
		log.Fatal(err)
	}
	conn.Close(ctx)
}
