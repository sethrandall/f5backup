<?php
include("include/session.php");
include("include/dbconnect.php");
include("include/dbcore.php");

// include common content
include("include/header.php");
include("include/menu.php");

$script = <<<EOD
\n<script>
// Filter rows using all column filter inputs simultaneously
function filterTable() {
   const filters = Array.from(document.querySelectorAll("#deviceTable .col-filter")).map(input => ({
      colIndex: parseInt(input.dataset.col, 10),
      value: input.value.trim().toLowerCase()
   }));

   const rows = document.querySelectorAll("#deviceTable tbody tr");
   let visibleIndex = 0;

   rows.forEach(row => {
      const cb = row.querySelector('input[type="checkbox"]');
      const isMatch = filters.every(filter => {
         if (!filter.value) return true;
         const cellText = row.cells[filter.colIndex].innerText.trim().toLowerCase();
         return cellText.includes(filter.value);
      });

      if (isMatch) {
         row.style.display = "";
         row.className = (visibleIndex % 2 === 0) ? "odd" : "even";
         if (cb) cb.disabled = false;
         visibleIndex++;
      } else {
         row.style.display = "none";
         if (cb) cb.disabled = true;
      }
   });
}

// Toggle only currently visible checkboxes from the header
function toggleAll(source) {
   const rows = document.querySelectorAll("#deviceTable tbody tr");
   rows.forEach(row => {
      const cb = row.querySelector('input[type="checkbox"]');
      if (!cb) return;

      if (source.checked) {
         // Only check rows that are currently visible
         if (row.style.display !== "none") {
            cb.checked = true;
         }
      } else {
         // Uncheck ALL rows, including hidden ones
         cb.checked = false;
      }
   });
}

// Sort table by column index and re-apply odd/even styling to visible rows
let sortDirections = {};
function sortTable(colIndex) {
   const table = document.getElementById("deviceTable");
   const tbody = table.tBodies[0];
   const rows = Array.from(tbody.rows);
   
   sortDirections[colIndex] = !sortDirections[colIndex];
   const asc = sortDirections[colIndex];

   rows.sort((rowA, rowB) => {
      const cellA = rowA.cells[colIndex].innerText.trim().toLowerCase();
      const cellB = rowB.cells[colIndex].innerText.trim().toLowerCase();
      
      if (!isNaN(cellA) && !isNaN(cellB) && cellA !== "" && cellB !== "") {
         return asc ? cellA - cellB : cellB - cellA;
      }
      return asc ? cellA.localeCompare(cellB) : cellB.localeCompare(cellA);
   });

   let visibleIndex = 0;
   rows.forEach(row => {
      tbody.appendChild(row);
      if (row.style.display !== "none") {
         row.className = (visibleIndex % 2 === 0) ? "odd" : "even";
         visibleIndex++;
      }
   });
}
// Sync #selectAll checkbox state when individual checkboxes are clicked
document.querySelector("#deviceTable tbody").addEventListener("change", function(e) {
   if (e.target && e.target.type === "checkbox") {
      const selectAll = document.getElementById("selectAll");

      if (!e.target.checked) {
         // Immediately uncheck master box if any single box is unchecked
         selectAll.checked = false;
      } else {
         // Optional: Automatically check master box if ALL visible checkboxes are now checked
         const visibleCheckboxes = Array.from(
            document.querySelectorAll("#deviceTable tbody tr")
         )
            .filter(row => row.style.display !== "none")
            .map(row => row.querySelector('input[type="checkbox"]'))
            .filter(Boolean);

         selectAll.checked = visibleCheckboxes.length > 0 && visibleCheckboxes.every(cb => cb.checked);
      }
   }
});
</script>
EOD;


// If id param is present show device details
if ( isset($_GET["id"]) ) {
	include ("include/device_single.php");
} else {
// If prama id not present, the show device list
	$contents = <<<EOD
	<form action="devicemod.php" method="get">
		<table class="pagelet_table" id="deviceTable">
			<thead>
				<tr class="pglt_tb_hdr">
					<th><input type="checkbox" id="selectAll" onclick="toggleAll(this)"></th>
					<th onclick="sortTable(1)" style="cursor:pointer;">Device Name &#x2195;</th>
					<th onclick="sortTable(2)" style="cursor:pointer;">IP &#x2195;</th>
					<th onclick="sortTable(3)" style="cursor:pointer;">Status &#x2195;</th>
				</tr>
				<tr class="pglt_tb_filter">
					<th></th>
					<th><input type="text" class="col-filter" data-col="1" onkeyup="filterTable()" onkeydown="if(event.key==='Enter') event.preventDefault();" placeholder="Filter Cert..." style="width:95%;"></th>
					<th><input type="text" class="col-filter" data-col="2" onkeyup="filterTable()" onkeydown="if(event.key==='Enter') event.preventDefault();" placeholder="Filter Device..." style="width:95%;"></th>
					<th><input type="text" class="col-filter" data-col="3" onkeyup="filterTable()" onkeydown="if(event.key==='Enter') event.preventDefault();" placeholder="Filter CN..." style="width:95%;"></th>
				</tr>
			</thead>
			<tbody>\n
EOD;

	// loop through array to make device table
	$count = 1;
	foreach ($dbcore->query("SELECT NAME,ID,IP,IS_ENABLED FROM DEVICES ORDER BY NAME") as $row) {
		$name = $row['NAME'];
		$id = $row['ID'];
		$ip = $row['IP'];
		$status = $row['IS_ENABLED'] ? 'enabled' : 'disabled';
		if ($ip == "NULL") {$ip = "DNS";}; // set IP to DNS for devices w/o IPs
		$class = "even";
		if ($count & 1 ) {$class = "odd";};
		$contents .= <<<EOD
				<tr class="$class">
					<td><input type="checkbox" name="id[]" value="$id">
					</td>
					<td>
						<a href="devices.php?page=device&id=$id">$name</a>
					</td>
					<td>$ip</td>
					<td>$status</td>
				</tr> 
EOD;
		$count++;
	};
	$contents .= <<<EOD
			</tbody>
		</table>
		<input type="submit" name="page" value="Add">
		<input type="submit" name="page" value="Delete">
		<input type="submit" name="page" value="Enable">
		<input type="submit" name="page" value="Disable">
	</form> 
EOD;
};

// Page HTML
?>
	<div id="pagelet_title">
		<a href="devices.php">F5 Devices</a> <?php if ( isset($title) ) {echo "> $title";} ?> 
	</div>
	<div id="pagelet_body">
<?php
echo $contents;

echo "</div>";
include("include/footer.php");
echo $script;

/* Close DB  */
$dbh = null;
$dbcore = null;

?>
