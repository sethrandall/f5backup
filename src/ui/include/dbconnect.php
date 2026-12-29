<?php
try {
	/*** connect to SQLite database ***/
	$dbh = new PDO("sqlite:../db/ui.db");
	$dbm = new PDO("sqlite:../db/main.db");
	}
catch(PDOException $e) {
	echo $e->getMessage();
}
?>