#!/bin/bash
echo -e "Check Status: Non-Compliant. McAfee databases are older"
llds
exit "${XCCDF_RESULT_FAIL:-102}"