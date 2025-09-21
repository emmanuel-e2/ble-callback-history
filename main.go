package main

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"math"
	"net"
	"net/http"
	"os"
	"strconv"
	"time"

	"cloud.google.com/go/cloudsqlconn"
	"github.com/gorilla/mux"
	"github.com/jackc/pgx/v5/pgxpool"
)

var dbPool *pgxpool.Pool

// CallbackData represents the extracted fields from the JSON body
type CallbackData struct {
	PayloadType string `json:"type"`
	Timestamp   string `json:"timestamp"`
	DeviceID    string `json:"deviceId"`
	FullJSON    string
}

// Handler for receiving callbacks
func receiveCallback(w http.ResponseWriter, r *http.Request) {
	body, err := io.ReadAll(r.Body)
	if err != nil {
		log.Printf("Error reading request body: %v", err)
		http.Error(w, "Failed to read request body", http.StatusInternalServerError)
		return
	}

	var parsedBody map[string]interface{}
	if err := json.Unmarshal(body, &parsedBody); err != nil {
		log.Printf("Error unmarshaling JSON: %v", err)
		http.Error(w, "Invalid JSON", http.StatusBadRequest)
		return
	}

	callback := CallbackData{
		FullJSON:    string(body),
		PayloadType: getStringField(parsedBody, "type"),
		Timestamp:   getStringField(parsedBody, "timestamp"),
		DeviceID:    getStringField(parsedBody, "deviceId"),
	}

	if err := storeCallback(callback); err != nil {
		http.Error(w, "Failed to store callback", http.StatusInternalServerError)
		log.Println("Failed to store callback")
		return
	}

	w.WriteHeader(http.StatusOK)
	_, _ = w.Write([]byte("Callback received"))
}

// Helper function to safely get a string field from the JSON map
func getStringField(data map[string]interface{}, field string) string {
	if val, ok := data[field]; ok {
		switch v := val.(type) {
		case string:
			return v
		case float64:
			return fmt.Sprintf("%f", v)
		case int:
			return fmt.Sprintf("%d", v)
		case int64:
			return fmt.Sprintf("%d", v)
		default:
			return ""
		}
	}
	return ""
}

// Store the callback data in PostgreSQL
func storeCallback(data CallbackData) error {
	if dbPool == nil {
		return fmt.Errorf("database connection pool is not initialized")
	}

	unixVal, err := strconv.ParseFloat(data.Timestamp, 64)
	if err != nil {
		log.Printf("Error converting timestamp '%s' to float: %v", data.Timestamp, err)
		return fmt.Errorf("failed to parse timestamp '%s': %w", data.Timestamp, err)
	}

	var timestamp time.Time
	if unixVal >= 1e12 {
		ms := int64(math.Round(unixVal))
		sec := ms / 1000
		nsec := (ms % 1000) * int64(time.Millisecond)
		timestamp = time.Unix(sec, nsec)
	} else {
		seconds := int64(unixVal)
		nanoseconds := int64((unixVal - math.Floor(unixVal)) * 1e9)
		timestamp = time.Unix(seconds, nanoseconds)
	}

	devMacBytes, err := hex.DecodeString(data.DeviceID)
	if err != nil {
		log.Printf("Error converting DeviceID '%s' to bytea (hex decode failed): %v", data.DeviceID, err)
		return fmt.Errorf("failed to decode DeviceID '%s' to bytea: %w", data.DeviceID, err)
	}

	query := `INSERT INTO callbacks_history (timestamp, device_mac, message_type, jsonbody) VALUES ($1, $2, $3, $4)`

	_, err = dbPool.Exec(context.Background(), query, timestamp, devMacBytes, data.PayloadType, data.FullJSON)
	if err != nil {
		log.Printf("Error executing query: %v", err)
		return err
	}
	log.Printf("Callback data from %s (%s) inserted into callbacks_history.", data.DeviceID, timestamp.Format("2006-01-02 15:04:05"))
	return nil
}

// Function to connect to the PostgreSQL database using Cloud SQL
func connectDB() (*pgxpool.Pool, error) {
	dbUser := os.Getenv("DB_USER")
	dbPassword := os.Getenv("DB_PASSWORD")
	dbName := os.Getenv("DB_NAME")
	instanceConnectionName := os.Getenv("INSTANCE_CONNECTION_NAME")

	dsn := fmt.Sprintf("user=%s password=%s database=%s", dbUser, dbPassword, dbName)
	config, err := pgxpool.ParseConfig(dsn)
	if err != nil {
		return nil, err
	}

	var opts []cloudsqlconn.Option

	d, err := cloudsqlconn.NewDialer(context.Background(), opts...)
	if err != nil {
		return nil, err
	}

	config.ConnConfig.DialFunc = func(ctx context.Context, network, instance string) (net.Conn, error) {
		return d.Dial(ctx, instanceConnectionName)
	}

	var pool *pgxpool.Pool
	for i := 0; i < 5; i++ { // Retry up to 5 times
		pool, err = pgxpool.NewWithConfig(context.Background(), config)
		if err == nil {
			if err := pool.Ping(context.Background()); err == nil {
				log.Println("Successfully connected to database.")
				return pool, nil
			}
		}
		log.Printf("Failed to connect to database. Retrying in %v...", 3*time.Second)
		time.Sleep(3 * time.Second)
	}

	log.Println("Failed to connect to database after multiple retries.")
	return nil, fmt.Errorf("failed to connect to database after multiple retries: %v", err)
}

func main() {
	// Initialize the database connection pool ONCE when the service starts
	var err error
	dbPool, err = connectDB()
	if err != nil {
		log.Fatalf("Failed to initialize database connection pool: %v", err)
	}
	defer dbPool.Close()

	// Get the port from the environment variable provided by Cloud Run
	port := os.Getenv("PORT")
	if port == "" {
		port = "8080"
	}

	// Setup routes
	r := mux.NewRouter()
	r.HandleFunc("/callback", receiveCallback).Methods("POST")

	// Start the server
	log.Println("Server started on port " + port)
	log.Fatal(http.ListenAndServe(":"+port, r))
}
