(* Copyright (C) 2017--2026  Petter A. Urkedal <paurkedal@gmail.com>
 *
 * This library is free software; you can redistribute it and/or modify it
 * under the terms of the GNU Lesser General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or (at your
 * option) any later version, with the LGPL-3.0 Linking Exception.
 *
 * This library is distributed in the hope that it will be useful, but WITHOUT
 * ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
 * FITNESS FOR A PARTICULAR PURPOSE.  See the GNU Lesser General Public
 * License for more details.
 *
 * You should have received a copy of the GNU Lesser General Public License
 * and the LGPL-3.0 Linking Exception along with this library.  If not, see
 * <http://www.gnu.org/licenses/> and <https://spdx.org>, respectively.
 *)

(** PostgreSQL driver for Caqti (bindings).

    This driver is implemented in terms of the postgresql OPAM package which
    provides bindings for the PostgreSQL C client library.

    The driver registers the private [framework-postgresql] scheme. It expects
    query-only URIs with an explicit absolute Unix-socket directory, database and
    user. The driver constructs a libpq connection string with fixed endpoint
    defaults and suppresses libpq notices. Framework applications use the typed
    database facade. *)

(** {1 Error Details}

    The following gives access to diagnostics collected from the PostgreSQL
    connection and result objects. *)

type Caqti.Error.msg +=
  | Connect_error_msg of {
      error: Postgresql.error;
        (** The exception raised by postgresql-ocaml. *)
    }
    (** An exception was raised while attempting to connect to the database. *)

  | Connection_error_msg of {
      error: Postgresql.error;
        (** The exception raised by postgresql-ocaml. *)
      connection_status: Postgresql.connection_status;
        (** The connection status reported by [PQstatus]. *)
    }
    (** An exception was raised while operating on the database connection. *)

  | Result_error_msg of {
      error_message: string;
        (** The error message from [PQresultErrorMessage]. *)
      sqlstate: string;
        (** The SQLSTATE error field. *)
    }
    (** An error was reported on the result from a database operation. *)
