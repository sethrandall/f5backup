<?php
/* RBAC permissions
Add the role ID to the permissions array for the required
level to restrict access. Remove the permissions array to 
allow all. 

$permissions = array(1,2,3);

1 - Administrator
2 - Device Admin
3 - Operator
4 - Guest
*/
$permissions = array(1);

include("include/session.php");
include("include/dbconnect.php");
include("include/dbcore.php");

// include common content
include("include/header.php");
include("include/menu.php");

// Get settings from DB
$dbh->beginTransaction();
$dbcore->beginTransaction();

// Get timeout from DB
$sth = $dbh->prepare("SELECT VALUE FROM SETTINGS_INT WHERE NAME = 'timeout'");
$sth->execute();
$timeout = $sth->fetchColumn();

// Get MOTD from DB
$sth = $dbh->prepare("SELECT MOTD FROM MOTD WHERE ID = 1");
$sth->execute();
$motd = $sth->fetchColumn();
$sth = null;

// Get Logging level from DB
$sth = $dbcore->prepare("SELECT LEVEL FROM LOGGING WHERE NAME = 'BACKUPJOB'");
$sth->execute();
$backupjob_log_level = $sth->fetchColumn();

$sth = $dbcore->prepare("SELECT LEVEL FROM LOGGING WHERE NAME = 'BACKUPD'");
$sth->execute();
$backupd_log_level = $sth->fetchColumn();

// Commit lookups
$dbh->commit();
$dbcore->commit();

// Update values for post
$post = 0;
$updates = '';
if ($_SERVER['REQUEST_METHOD'] == "POST") {

	$dbh->beginTransaction();
	$dbcore->beginTransaction();
	
	// Timeout update
	if ( $_POST["timeout"] != $timeout ) {
	// Update timeout if value is new
		$post++;
		$updates .= '"Timeout" ';
		$timeout = $_POST["timeout"];
		
		// Write new timeout to DB
		$sth = $dbh->prepare("UPDATE SETTINGS_INT SET VALUE = ? WHERE NAME = 'timeout'");
		$sth->bindParam(1,$_POST["timeout"]); 
		$sth->execute();
	};
	
	// MOTD update
	$post_motd = str_replace("\r", '',$_POST["motd"]); // Remove CR
	if ( $post_motd != $motd ) {
	// Update motd if value is new
		$post++;
		$updates .= '"Login Banner" ';
		$motd = $post_motd;
		
		$sth = $dbh->prepare("UPDATE MOTD SET MOTD = ? WHERE ID = 1");
		$sth->bindParam(1,$post_motd); 
		$sth->execute();
	};	
	
	// Backup Job Log Level update
	if ( $_POST["backupjob_log_level"] != $backupjob_log_level ) {
		$post++;
		$updates .= '"Backup Job Log Level" ';
		$backupjob_log_level = $_POST["backupjob_log_level"];
		
		$sth = $dbcore->prepare("UPDATE LOGGING SET LEVEL = ? WHERE NAME = 'BACKUPJOB'");
		$sth->bindParam(1,$_POST["backupjob_log_level"]); 
		$sth->execute();
	};

	// Backup Daemon Log Level update
	if ( $_POST["backupd_log_level"] != $backupd_log_level ) {
		$post++;
		$updates .= '"Backup Daemon Log Level" ';
		$backupd_log_level = $_POST["backupd_log_level"];
		
		$sth = $dbcore->prepare("UPDATE LOGGING SET LEVEL = ? WHERE NAME = 'BACKUPD'");
		$sth->bindParam(1,$_POST["backupd_log_level"]); 
		$sth->execute();
	};
	$dbh->commit();
	$dbcore->commit();
};

// Build select options for Log Level
$logLevel = array (
	'DEBUG',
	'INFO',
	'WARNING',
	'ERROR',
	'CRITICAL'
);
$jobLogLevel = '';
foreach ($logLevel as $value) {
	$select = '';
	if ($value == $backupjob_log_level) { $select = ' selected'; }
	$jobLogLevel .= "\t\t\t\t\t<option value=\"$value\"$select>$value</option>\n";
}

$daemonLogLevel = '';
foreach ($logLevel as $value) {
	$select = '';
	if ($value == $backupd_log_level) { $select = ' selected'; }
	$daemonLogLevel .= "\t\t\t\t\t<option value=\"$value\"$select>$value</option>\n";
}

$contents = '';
if ( $post > 0 ) { $contents .= "<p>The following items have been updated: $updates</p>"; };
if ($_SERVER['REQUEST_METHOD'] == "POST" && $post == 0) {
	$contents .= "<p>No settings where updated</p>";
};
$contents .= <<<EOD
	<form action="generalsettings.php" method="post">
	<table class="pagelet_table">
		<tr class="pglt_tb_hdr">
			<td>Setting</td>
			<td>Value</td>
		</tr>
		<tr class="odd">
			<td>Timeout</td>
			<td>
				<input type="text" name="timeout" size="10" maxlength="5" value="$timeout">
			</td>
		</tr>
		<tr class="even">
			<td>Login Banner</td>
			<td>
				<textarea cols="35" rows="10" name="motd">$motd</textarea>
			</td>
		</tr>
		<tr class="odd">
			<td>Backup Job Log Level</td>
			<td>
				<select name="backupjob_log_level">
$jobLogLevel
				</select>
			</td>
		</tr>
		<tr class="even">
			<td>Backup Daemon Log Level</td>
			<td>
				<select name="backupd_log_level">
$daemonLogLevel
				</select>
			</td>
		</tr>
	</table>
	<input type="submit" name="submit" value="Update">
	</form>
EOD;
// Page HTML
?>
	<div id="pagelet_title">
		<a href="settings.php">Settings</a> > General Settings
	</div>
	<div id="pagelet_body">
<?php
echo $contents."\n";

echo "</div>";
include("include/footer.php");

// Close DB connection
$dbh = null;
$dbcore = null;
?>
