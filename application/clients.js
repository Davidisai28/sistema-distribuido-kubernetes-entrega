import { MongoClient } from "mongodb";
import mysql from "mysql2/promise";
import { createClient, createSentinel } from "redis";

export const required = (name) => {
  const value = process.env[name];
  if (!value) {
    throw new Error(`Missing required environment variable: ${name}`);
  }
  return value;
};

export const pool = mysql.createPool({
  host: required("DB_HOST"),
  port: Number(process.env.DB_PORT || 3306),
  database: required("DB_NAME"),
  user: required("DB_USER"),
  password: required("DB_PASSWORD"),
  waitForConnections: true,
  connectionLimit: Number(process.env.DB_POOL_LIMIT || 10),
  queueLimit: Number(process.env.DB_POOL_QUEUE_LIMIT || 50),
});

const mongoSeeds = process.env.MONGO_HOSTS ||
  `${required("MONGO_HOST")}:${Number(process.env.MONGO_PORT || 27017)}`;

export const mongo = new MongoClient(
  `mongodb://${mongoSeeds}/${encodeURIComponent(required("MONGO_DB"))}`,
  {
    auth: {
      username: required("MONGO_USER"),
      password: required("MONGO_PASSWORD"),
    },
    authSource: "admin",
    serverSelectionTimeoutMS: Number(process.env.MONGO_SELECTION_TIMEOUT_MS || 5000),
    replicaSet: process.env.MONGO_REPLICA_SET || undefined,
  },
);
const sentinelNodes = process.env.REDIS_SENTINELS
  ? process.env.REDIS_SENTINELS.split(",").map((entry) => {
      const [host, port] = entry.trim().split(":");
      return { host, port: Number(port || 26379) };
    })
  : null;

const redisCredentials = {
  username: process.env.REDIS_USERNAME || undefined,
  password: process.env.REDIS_PASSWORD || undefined,
};

export const redis = sentinelNodes
  ? createSentinel({
      name: required("REDIS_SENTINEL_NAME"),
      sentinelRootNodes: sentinelNodes,
      sentinelClientOptions: {
        username: process.env.REDIS_SENTINEL_USERNAME || undefined,
        password: process.env.REDIS_SENTINEL_PASSWORD || undefined,
      },
      nodeClientOptions: {
        ...redisCredentials,
        disableOfflineQueue: true,
      },
    })
  : createClient({
      disableOfflineQueue: true,
      ...redisCredentials,
      socket: {
        host: required("REDIS_HOST"),
        port: Number(process.env.REDIS_PORT || 6379),
      },
    });
redis.on("error", (error) => console.error("Redis client error:", error));
