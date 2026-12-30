<?php
// Check ID query param, error page if not number
$ID = $_GET["id"];
if (is_numeric($ID)) {

	// Get device from DB
	$sth = $dbcore->prepare("SELECT NAME,ID,IP,CID_TIME,DATE_ADDED,LAST_DATE,
								VERSION,BUILD,MODEL,HOSTNAME,DEV_TYPE,SERIAL,ACT_PARTITION,USERNAME,IS_ENABLED
								FROM DEVICES WHERE ID = ?");
	$sth->bindParam(1,$ID); 
	$sth->execute();
	$row = $sth->fetch();

	$cid = 0;
	$last_date = 0;
	$name = $row['NAME'];
	$title = $name;
	$ip = $row['IP'];
#	$status = $row['STATUS'] ? 'enabled' : 'disabled';
	if ($row['CID_TIME'] > 0) {$cid = date('Y-m-d H:i:s',$row['CID_TIME']); };
	$date_added = date('Y-m-d H:i:s',$row['DATE_ADDED']);
	if ($row['LAST_DATE'] > 0) {$last_date = date('Y-m-d H:i:s',$row['LAST_DATE']); };
	if ($ip == "NULL") {$ip = "DNS";}; // set IP to DNS for devices w/o IPs
	$ver = $row['VERSION'];
	$build = $row['BUILD'];
	$model = $row['MODEL'];
	$host = $row['HOSTNAME'];
	$type = $row['DEV_TYPE'];
	$serial = $row['SERIAL'];
	$part = $row['ACT_PARTITION'];
	$user = $row['USERNAME'];
	$status = $row['IS_ENABLED'] ? 'ENABLED' : 'DISABLED';

	// Is this a POST ?
	if ($_SERVER['REQUEST_METHOD'] == "POST") {
		$updates = '';
		$post = 0;

		include("include/device_single_post.php");

		// Was anything updated -- Do something about errors
		if ( $post > 0 ) { 
			$message .= "<p>The following items have been updated: $updates</p>"; 
		} else {
			$message .= "<p>No settings where updated.</p>";
		};

		//Was there any errors /
		if (isset($error) ) {$message = "<p class=\"error\">Error: $error</p>";};
	};

	$deviceStatus = '';
	foreach (array ( 0=>'DISABLED', 1=>'ENABLED') as $index => $value) {
		$select = '';
		if ($value == $status) { $select = ' selected'; }
		$deviceStatus .= "\t\t\t\t\t<option value=\"$index\"$select>$value</option>\n";
	}

	$contents = <<<EOD
	$message
<table class="pagelet_table">
	<tr class="pglt_tb_hdr">
		<td>IP Address</td><td>Hostname on Device</td><td>Date Added to DB</td>
	</tr>
	<tr class="odd">
		<td>$ip</td><td>$host</td><td>$date_added</td>
	</tr>
</table>
<br />
<strong>Hardware Details</strong>
<table class="pagelet_table">
	<tr class="pglt_tb_hdr">
		<td>Model</td><td>Device Type</td><td>Serial #</td>
	</tr>
	<tr class="odd">
		<td>$model</td><td>$type</td>
		<td>$serial</td>
	</tr>
</table>
<br />
<strong>Software Details</strong>
<table class="pagelet_table">
	<tr class="pglt_tb_hdr">
		<td>Version</td><td>Build</td><td>Active Partition</td>
	</tr>
	<tr class="odd">
		<td>$ver</td><td>$build</td><td>$part</td>
	</tr>
</table>
<br />
<strong>Backup Info</strong>
<table class="pagelet_table">
	<tr class="pglt_tb_hdr">
		<td>CID Time</td><td>Date of Last Backup</td>
	</tr>
	<tr class="odd">
		<td>$cid</td><td>$last_date</td>
	</tr>
</table>
<br />
<strong>Backup Settings</strong>
<form action="devices.php?page=device&id=$ID"method="post">
	<table class="pagelet_table">
		<tr class="pglt_tb_hdr"><td>Backup Setting</td><td>Value</td></tr>
			<tr class="odd"><td>Backup Job Log Level</td>
				<td><select name="device_status">
$deviceStatus
				</select></td>
			</tr>
			<tr class="even">
				<td>Backup User Name</td>
				<td><input type="text" name="user" size="15" maxlength="50" value="$user"></td>
			</tr>
			<tr class="odd"><td>Backup User Password</td>
				<td><input type="password" name="password" class="input" maxlength="50" value="nochange"></td>
			</tr>
			<tr class="even"><td>Confirm Password</td>
				<td><input type="password" name="password2" class="input" maxlength="50" value="nochange"></td>
			</tr>
		</table>
		<input type="submit"name="submit"value="Update">
	</form>
<br />\n
EOD;
//		<td>Hostname (on box)</td><td>$host</td>
// Create UCS listingg
	$contents .= <<<EOD
<table class="pagelet_table">
	<tr class="pglt_tb_hdr"><td colspan="3">Archive files</td></tr>\n
EOD;
	// Get list of files from DB
	$sth = $dbcore->prepare("SELECT ID,DIR,FILE FROM ARCHIVE WHERE DEVICE = ?"
								."ORDER BY FILE");
	$sth->bindParam(1,$ID); 
	$sth->execute();		
	$count = 0;
	$columns = 0;

	foreach ($sth->fetchAll() as $row) {
		$class = "even";
		$ucs_id = $row['ID'] ;
		$file = $row['FILE'] ;
		if ($columns & 1 ) {$class = "odd";};
		if ($count == 0) {$contents .= "\t\t<tr class=\"$class\">";}; //start new row
		$contents .= "<td><a href=\"download.php?id=$ucs_id\">$file</a></td>";
		$count++;
		if ($count == 3) { // on 3rd loop close row and reset counter
			$contents .= "</tr>\n";
			$count = 0;
			$columns++;
		};
	};
	
	// If row did not complete then fill it in
	if ($count > 0) {
		for ($x=$count; $x<3; $x++) {
			$contents .= "<td></td>";
			if ($x == 2) { $contents .= "</tr>\n";};	// add row end
		};
	};
	$contents .= "\t</table>\n";
} else {
// Error message if id is not number
	$contents = "<p><strong>Error:</strong> \"$ID\" is not a valid input</p>\n";
};
?>
