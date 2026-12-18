-- A2-00: 新建独立数仓库，与旧库 fba_tracking 物理隔离
CREATE DATABASE IF NOT EXISTS fba_dw
  DEFAULT CHARACTER SET utf8mb4
  COLLATE utf8mb4_unicode_ci;

USE fba_dw;
